import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_atproto/devolve_atproto.dart' show checkPdsOrigin;
import 'package:devolve_atproto/player_service_auth.dart';
import 'package:http/browser_client.dart';
import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

import 'browser_dpop.dart';
import '../records/public_records.dart';

const _callbackChannel = 'devolve:public-player-oauth';
const _launchFragment = 'devolve-oauth-launch=';
String _launchChannel(String nonce) => '$_callbackChannel:launch:$nonce';

// An embedded, cross-origin-isolated Game CDN shell can open a new tab,
// but Chrome returns no WindowProxy. Bootstrap that tab on the CDN origin
// and send the eventual authorization URL over a private broadcast channel.
void _waitForAuthorization(String nonce) {
  web.document.querySelector('p')?.textContent = 'Preparing your sign-in…';
  final channel = web.BroadcastChannel(_launchChannel(nonce));
  final timeout = Timer(const Duration(minutes: 2), () {
    channel.close();
    web.document.querySelector('p')?.textContent =
        'Sign-in timed out. Return to the game and retry.';
  });
  channel.onmessage = ((web.MessageEvent event) {
    final data = event.data;
    if (!data.isA<JSString>()) return;
    final value = (data as JSString).toDart;
    if (value == 'cancel') {
      timeout.cancel();
      channel.close();
      web.window.close();
      return;
    }
    final url = Uri.tryParse(value);
    if (url == null ||
        !url.hasAuthority ||
        url.userInfo.isNotEmpty ||
        !url.isScheme('https')) {
      return;
    }
    timeout.cancel();
    channel.close();
    web.window.location.replace(url.toString());
  }).toJS;
  channel.postMessage('ready'.toJS);
}

/// Runs on the configured same-origin redirect page. A broadcast also works
/// when cross-origin isolation severed the popup's opener during sign-in.
bool completePlayerOAuthCallback() {
  final uri = Uri.base;
  if (uri.fragment.startsWith(_launchFragment)) {
    final nonce = uri.fragment.substring(_launchFragment.length);
    if (RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(nonce)) {
      web.window.history.replaceState(
        null,
        '',
        uri.removeFragment().toString(),
      );
      _waitForAuthorization(nonce);
      return true;
    }
  }
  if (!uri.hasAuthority ||
      !uri.queryParameters.containsKey('state') ||
      !(uri.queryParameters.containsKey('code') ||
          uri.queryParameters.containsKey('error'))) {
    return false;
  }
  web.window.history.replaceState(null, '', uri.replace(query: '').toString());
  final channel = web.BroadcastChannel(_callbackChannel);
  channel.postMessage(uri.toString().toJS);
  channel.close();
  web.window.close();
  return true;
}

/// Opens the authorization window in the current click before discovery awaits.
/// [launchPage] is the hosted same-origin callback page, which also handles
/// launching detached authorization tabs from an embedded Game CDN shell.
Future<BrowserPlayerGrant> openPublicPlayerOAuth({
  required Uri clientId,
  required Uri appView,
  required String handle,
  Uri? plcDirectory,
  Uri? launchPage,
}) async {
  checkPdsOrigin(appView);
  if (handle.trim().isEmpty) {
    throw ArgumentError('Enter an AT Protocol handle.');
  }
  web.Window? popup;
  web.BroadcastChannel? launchChannel;
  Completer<void>? launchReady;
  if (launchPage == null) {
    popup = web.window.open('about:blank', '_blank');
    if (popup == null) {
      throw StateError(
        'The sign-in window was blocked. Start sign-in from a button.',
      );
    }
    popup.opener = null;
  } else {
    if (launchPage.origin != Uri.base.origin ||
        launchPage.userInfo.isNotEmpty ||
        launchPage.hasQuery ||
        launchPage.hasFragment) {
      throw ArgumentError('Expected a same-origin OAuth launch page.');
    }
    final nonce = oauthRandom();
    final ready = launchReady = Completer<void>();
    launchChannel = web.BroadcastChannel(_launchChannel(nonce));
    launchChannel.onmessage = ((web.MessageEvent event) {
      final data = event.data;
      if (data.isA<JSString>() &&
          (data as JSString).toDart == 'ready' &&
          !ready.isCompleted) {
        ready.complete();
      }
    }).toJS;
    web.window.open(
      launchPage.replace(fragment: '$_launchFragment$nonce').toString(),
      '_blank',
      'noopener',
    );
  }
  final transport = BrowserClient();
  final signer = BrowserDPoPSigner();
  final channel = web.BroadcastChannel(_callbackChannel);
  final states = _PendingAuthorization();
  final callback = Completer<Uri>();
  Uri? redirect;
  channel.onmessage = ((web.MessageEvent event) {
    final data = event.data;
    if (!data.isA<JSString>() || callback.isCompleted) return;
    final uri = Uri.tryParse((data as JSString).toDart);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.origin != redirect?.origin ||
        uri.path != redirect?.path ||
        uri.hasFragment ||
        uri.queryParametersAll.values.any((values) => values.length != 1) ||
        states.state == null ||
        uri.queryParameters['state'] != states.state) {
      return;
    }
    callback.complete(uri);
  }).toJS;

  try {
    if (launchReady != null) {
      await launchReady.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          throw StateError(
            'The sign-in window did not open. Allow pop-ups and retry.',
          );
        },
      );
    }
    final metadata = await _clientMetadata(clientId, transport);
    final redirects = metadata['redirect_uris'];
    if (redirects is! List) {
      throw StateError('OAuth client metadata has no redirect URI.');
    }
    redirect = redirects
        .whereType<String>()
        .map(Uri.tryParse)
        .nonNulls
        .where(
          (uri) =>
              uri.hasAuthority &&
              uri.origin == Uri.base.origin &&
              uri.userInfo.isEmpty &&
              !uri.hasQuery &&
              !uri.hasFragment,
        )
        .firstOrNull;
    if (redirect == null) {
      throw StateError('The OAuth client needs a redirect URI on this origin.');
    }
    final scope = metadata['scope'];
    final scopes = scope is String
        ? scope.split(RegExp(r'\s+')).toSet()
        : <String>{};
    final serviceScope = playerSessionScope(appView);
    if (!scopes.containsAll({
          'atproto',
          'repo:gg.devolve.world',
          'blob:*/*',
          serviceScope,
        }) ||
        scopes.any(
          (s) =>
              !{'atproto', 'blob:*/*', serviceScope}.contains(s) &&
              !RegExp(
                r'^repo:[a-zA-Z0-9-]+(?:\.[a-zA-Z0-9-]+){2,}$',
              ).hasMatch(s),
        )) {
      throw StateError(
        'OAuth client metadata must declare specific player collections and the AppView session scope.',
      );
    }
    final oauth = OAuthClient(
      OAuthClientMetadata(
        clientId: clientId.toString(),
        applicationType: metadata['application_type'] as String? ?? 'web',
        clientName: metadata['client_name'] as String? ?? 'Devolve game',
        clientUri: metadata['client_uri'] as String? ?? redirect.origin,
        scope: scopes.join(' '),
        redirectUris: [redirect.toString()],
        tokenEndpointAuthMethod: 'none',
      ),
      httpClient: transport,
      identityResolver: HttpIdentityResolver(
        httpClient: transport,
        plcDirectory: plcDirectory?.toString() ?? 'https://plc.directory',
      ),
      signer: signer,
      stateStore: states,
    );
    final authorization = await oauth
        .authorize(handle.trim())
        .timeout(const Duration(seconds: 60));
    if (launchChannel != null) {
      launchChannel.postMessage(authorization.toString().toJS);
    } else {
      popup!.location.replace(authorization.toString());
    }
    final returned = await callback.future.timeout(const Duration(minutes: 5));
    final session = await oauth.callback(returned.toString());
    if (!session.scope.split(RegExp(r'\s+')).toSet().containsAll(scopes)) {
      throw StateError(
        'The player did not grant the permissions requested by the game.',
      );
    }
    final grant = BrowserPlayerGrant._(
      transport,
      signer,
      oauth,
      session,
      scopes,
    );
    await grant._exchange(appView);
    return grant;
  } catch (_) {
    transport.close();
    await signer.close();
    rethrow;
  } finally {
    channel.close();
    launchChannel?.postMessage('cancel'.toJS);
    launchChannel?.close();
    popup?.close();
  }
}

Future<Map<String, dynamic>> _clientMetadata(
  Uri id,
  http.Client transport,
) async {
  if (id.userInfo.isNotEmpty || id.hasFragment || !id.hasAuthority) {
    throw ArgumentError('Invalid OAuth client ID.');
  }
  if (id.origin == 'http://localhost' &&
      !id.hasPort &&
      const {'', '/'}.contains(id.path)) {
    return {
      'client_id': id.toString(),
      'redirect_uris': id.queryParametersAll['redirect_uri'] ?? [],
      'scope': id.queryParameters['scope'] ?? 'atproto',
    };
  }
  if (!id.isScheme('https') || id.hasPort) {
    throw ArgumentError(
      'Use an HTTPS OAuth client ID or a localhost development client.',
    );
  }
  final request = http.Request('GET', id)..followRedirects = false;
  final metadata = await _json(
    await transport.send(request),
    'OAuth client metadata',
  );
  if (metadata['client_id'] != id.toString() ||
      metadata['token_endpoint_auth_method'] != 'none' ||
      metadata['dpop_bound_access_tokens'] != true) {
    throw StateError('Invalid public OAuth client metadata.');
  }
  return metadata;
}

Future<Map<String, dynamic>> _json(
  http.StreamedResponse response,
  String operation,
) async {
  final body = await http.Response.fromStream(
    response,
  ).timeout(const Duration(seconds: 30));
  if (body.statusCode != 200) {
    throw StateError('$operation failed (HTTP ${body.statusCode}).');
  }
  return jsonDecode(body.body) as Map<String, dynamic>;
}

final class _PendingAuthorization implements OAuthStateStore {
  OAuthContext? _value;
  String? get state => _value?.state;

  @override
  Future<OAuthContext?> find(String state) async =>
      state == this.state ? _value : null;

  @override
  Future<void> set(String state, OAuthContext context) async =>
      _value = context;

  @override
  Future<void> delete(String state) async {
    if (state == this.state) _value = null;
  }
}

/// One browser OAuth grant. Retains PDS credentials only in the authorizing
/// browser and signs requests only for the verified player's repository.
final class BrowserPlayerGrant extends http.BaseClient {
  BrowserPlayerGrant._(
    this._transport,
    this._signer,
    OAuthClient oauth,
    OAuthSession session,
    Set<String> scopes,
  ) : did = session.sub,
      pds = Uri.parse(session.pds),
      _collections = {
        for (final scope in scopes.where((s) => s.startsWith('repo:')))
          scope.substring(5),
      },
      _manager = OAuthSessionManager.fromSession(
        session,
        client: oauth,
        signer: _signer,
      );

  final String did;
  final Uri pds;
  final BrowserClient _transport;
  final BrowserDPoPSigner _signer;
  final OAuthSessionManager _manager;
  final Set<String> _collections;
  late final String appViewSession;
  bool _closed = false;

  PlayerSession player(String handle) => PlayerSession.authorized(
    did: did,
    handle: handle,
    pdsUrl: pds,
    client: this,
    appViewSession: appViewSession,
  );

  Future<void> _exchange(Uri appView) async {
    final url = pds
        .resolve('/xrpc/com.atproto.server.getServiceAuth')
        .replace(
          queryParameters: {
            'aud': playerSessionAudience(appView),
            'lxm': playerSessionMethod,
            'exp': (DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60)
                .toString(),
          },
        );
    final proof = await _json(
      await _sendPds(http.Request('GET', url)),
      'PDS service authorization',
    );
    final jwt = proof['token'];
    if (jwt is! String || jwt.isEmpty) {
      throw StateError('PDS returned no service authorization.');
    }
    final exchange =
        http.Request('POST', appView.resolve('/ident/service-auth'))
          ..followRedirects = false
          ..headers['Authorization'] = 'Bearer $jwt';
    final reply = await _json(
      await _transport.send(exchange),
      'AppView session exchange',
    );
    final session = reply['session'];
    if (reply['did'] != did ||
        session is! String ||
        !session.startsWith('gs_')) {
      throw StateError('AppView returned a session for the wrong player.');
    }
    appViewSession = session;
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request is! http.Request ||
        request.url.origin != pds.origin ||
        request.url.userInfo.isNotEmpty ||
        request.url.hasFragment) {
      throw ArgumentError('Expected a request to the player repository.');
    }
    final path = request.url.path;
    final method = request.method;
    if (method == 'GET' && path == '/xrpc/com.atproto.repo.getRecord') {
      if (request.url.queryParameters['repo'] != did) {
        throw ArgumentError('Expected a record in the player repository.');
      }
    } else if (method == 'POST' &&
        const {
          '/xrpc/com.atproto.repo.putRecord',
          '/xrpc/com.atproto.repo.deleteRecord',
        }.contains(path)) {
      final record = jsonDecode(request.body);
      if (record is! Map ||
          record['repo'] != did ||
          !_collections.contains(record['collection'])) {
        throw ArgumentError(
          'The game lacks permission for this player collection.',
        );
      }
    } else if (method != 'POST' ||
        path != '/xrpc/com.atproto.repo.uploadBlob') {
      throw ArgumentError('Unsupported player repository operation.');
    }
    return _sendPds(request);
  }

  Future<http.StreamedResponse> _sendPds(http.Request original) async {
    if (_closed) throw StateError('The player session is closed.');
    for (var attempt = 0; attempt < 3; attempt++) {
      final session = await _manager.getSession();
      if (Uri.parse(session.pds).origin != pds.origin || session.sub != did) {
        throw StateError('The player repository changed. Sign in again.');
      }
      final request = http.Request(original.method, original.url)
        ..followRedirects = false
        ..bodyBytes = original.bodyBytes
        ..headers.addAll(
          await _manager.buildAuthHeaders(original.url, original.method),
        );
      final contentType = original.headers['content-type'];
      if (contentType != null) request.headers['Content-Type'] = contentType;
      final response = await _transport
          .send(request)
          .timeout(const Duration(seconds: 60));
      final nonce = response.headers['dpop-nonce'];
      if (nonce != null) await _manager.reportDpopNonce(request.url, nonce);
      if (attempt == 2 ||
          (response.statusCode != 400 && response.statusCode != 401)) {
        return response;
      }
      final result = await http.Response.fromStream(response);
      Object? error;
      try {
        error = jsonDecode(result.body);
      } on FormatException {
        // Return the original response for errors without a JSON body.
      }
      if (nonce != null && error is Map && error['error'] == 'use_dpop_nonce') {
        continue;
      }
      if (result.statusCode == 401 &&
          await _manager.refreshOnUnauthorized(
            usedAccessToken: session.accessToken,
          )) {
        continue;
      }
      return http.StreamedResponse(
        Stream.value(result.bodyBytes),
        result.statusCode,
        headers: result.headers,
      );
    }
    throw StateError('The player repository authorization expired.');
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _transport.close();
    unawaited(_signer.close().catchError((Object _) {}));
  }
}
