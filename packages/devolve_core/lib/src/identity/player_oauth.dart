import 'dart:convert';
import 'dart:math';

import 'package:devolve_atproto/devolve_atproto.dart' show checkPdsOrigin;
import 'package:http/http.dart' as http;
import 'package:pointycastle/digests/sha256.dart';

import '../records/public_records.dart';
import 'guest_account_client.dart' show GuestIdentityException;
import 'oauth_browser_native.dart'
    if (dart.library.js_interop) 'oauth_browser_web.dart';

export 'oauth_browser_native.dart'
    if (dart.library.js_interop) 'oauth_browser_web.dart'
    show hostedAppView, receivePlayerOAuthReturn;

Future<PlayerSession> signInPlayer(
  Uri appView,
  http.Client client,
  String handle, {
  String? game,
}) async {
  handle = handle.trim();
  if (handle.isEmpty) throw ArgumentError('Enter an AT Protocol handle.');
  checkPdsOrigin(appView);
  final random = Random.secure();
  final verifier = _hex(List.generate(32, (_) => random.nextInt(256)));
  final challenge = _hex(SHA256Digest().process(ascii.encode(verifier)));
  final browser = await OAuthBrowser.open(
    _hex(List.generate(32, (_) => random.nextInt(256))),
    appView,
    handle,
    challenge,
  );
  try {
    final hosted = browser.hostedResult;
    final (flow, code) = hosted == null
        ? await _openPlayerFlow(
            appView,
            client,
            browser,
            handle,
            challenge,
            game,
          )
        : await hosted.then((result) {
            final parts = result.split('.');
            return (parts.first, parts.last);
          });
    final reply = await _get(
      client,
      appView.resolve('/auth/result').replace(queryParameters: {'flow': flow}),
      headers: {
        'Authorization': 'Bearer $verifier',
        'X-Devolve-Player-Code': code,
      },
    );
    final token = reply['session'];
    final did = reply['did'];
    final pds = Uri.tryParse(reply['pds'] as String? ?? '');
    if (reply['status'] != 'ok' ||
        token is! String ||
        !token.startsWith('gs_') ||
        did is! String ||
        !did.startsWith('did:') ||
        pds == null) {
      throw const GuestIdentityException(
        'AppView returned an invalid player session.',
      );
    }
    checkPdsOrigin(pds);
    return PlayerSession.authorized(
      did: did,
      handle: (reply['handle'] as String?) ?? handle,
      pdsUrl: pds,
      client: _PlayerRepositoryClient(client, appView, pds, token),
      appViewSession: token,
    );
  } finally {
    await browser.close();
  }
}

Future<(String, String)> _openPlayerFlow(
  Uri appView,
  http.Client client,
  OAuthBrowser browser,
  String handle,
  String challenge,
  String? game,
) async {
  final start = await _get(
    client,
    appView
        .resolve('/auth/player/start')
        .replace(
          queryParameters: {
            'handle': handle,
            'format': 'json',
            'handoff': challenge,
            'return': browser.returnTo.toString(),
            'game': ?game,
          },
        ),
  );
  final flow = start['flow'];
  final url = Uri.tryParse(start['authorizationUrl'] as String? ?? '');
  final expires = start['expiresInMs'];
  if (flow is! String ||
      !RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(flow) ||
      url == null ||
      !url.hasAuthority ||
      url.origin != appView.origin ||
      url.userInfo.isNotEmpty ||
      url.hasFragment ||
      url.path != '/auth/continue' ||
      url.queryParameters['flow'] != flow ||
      expires is! int ||
      expires <= 0) {
    throw const GuestIdentityException(
      'AppView returned an invalid sign-in flow.',
    );
  }
  final code = await browser.authorize(
    url,
    flow,
    Duration(milliseconds: expires),
  );
  return (flow, code);
}

String _hex(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

Future<Map<String, dynamic>> _get(
  http.Client client,
  Uri url, {
  Map<String, String> headers = const {},
}) async {
  final request = http.Request('GET', url)
    ..followRedirects = false
    ..headers.addAll(headers);
  final response = await http.Response.fromStream(
    await client.send(request),
  ).timeout(const Duration(seconds: 60));
  Object? body;
  try {
    body = jsonDecode(response.body);
  } on FormatException {
    // A proxy or an older AppView may have replied with HTML.
  }
  if (response.statusCode != 200 || body is! Map<String, dynamic>) {
    final error = body is Map ? body['error'] : null;
    throw GuestIdentityException(
      error is Map && error['message'] is String
          ? error['message'] as String
          : 'AppView sign-in failed (HTTP ${response.statusCode}).',
      code: error is Map ? error['code'] as String? : null,
      statusCode: response.statusCode,
    );
  }
  return body;
}

/// Routes the existing repository APIs through the authorized AppView grant.
final class _PlayerRepositoryClient extends http.BaseClient {
  _PlayerRepositoryClient(this._client, this._appView, this._pds, this._token);

  final http.Client _client;
  final Uri _appView;
  final Uri _pds;
  final String _token;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    final url = request.url;
    if (request is! http.Request ||
        url.origin != _pds.origin ||
        url.pathSegments.length != 2 ||
        url.pathSegments.first != 'xrpc') {
      throw ArgumentError('Expected a request to the player repository.');
    }
    final proxy =
        http.Request(
            request.method,
            _appView.replace(
              pathSegments: ['auth', 'player', 'repo', url.pathSegments.last],
              query: url.hasQuery ? url.query : null,
            ),
          )
          ..followRedirects = false
          ..headers.addAll(request.headers)
          ..headers['Authorization'] = 'Bearer $_token'
          ..bodyBytes = request.bodyBytes;
    return _client.send(proxy);
  }
}
