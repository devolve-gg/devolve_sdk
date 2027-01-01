import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:atproto_oauth_client/atproto_oauth_client.dart';
import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:devolve_oauth/devolve_oauth.dart' show OAuthLoopback;
import 'package:devolve_publishing/devolve_publishing.dart'
    show
        PublishingException,
        decode,
        hashSecret,
        publisherOAuthScope,
        readJson,
        request,
        response;
import 'package:http/http.dart' as http;

const scope = publisherOAuthScope;
const buildScope = 'atproto repo:gg.devolve.game.build?action=create blob:*/*';

class SessionFile implements OAuthSessionStore {
  SessionFile(this.file, this.vault, {this.grant = scope, this.expectedDid});
  final String grant;
  final String? expectedDid;
  String get clientId => localhostClientId(
    grant,
    redirectUri: 'http://127.0.0.1${OAuthLoopback.path}',
  );
  final File file;
  final CredentialVault vault;
  String get _purpose => 'oauth/${file.uri.pathSegments.last}';

  Future<OAuthSession?> read() async => (await inspect())?.session;

  /// Inspect a saved login without refreshing it or signing in.
  Future<({OAuthSession session, bool legacy})?> inspect() async {
    if (!await file.exists()) return null;
    final raw = await file.readAsString();
    final session = OAuthSession.fromJson(
      jsonDecode(await vault.open(_purpose, raw)) as Map<String, dynamic>,
    );
    if ((expectedDid != null && session.sub != expectedDid) ||
        session.clientId != clientId ||
        session.tokenType.toLowerCase() != 'dpop' ||
        !grant.split(' ').every(session.scope.split(' ').contains)) {
      throw StateError('Run devolve login again to approve publishing access.');
    }
    return (session: session, legacy: false);
  }

  @override
  Future<OAuthSession?> find(String sub) async {
    final session = await read();
    return session?.sub == sub ? session : null;
  }

  @override
  Future<void> set(String sub, OAuthSession session) async {
    if (sub != session.sub ||
        (expectedDid != null && sub != expectedDid) ||
        session.clientId != clientId ||
        session.tokenType.toLowerCase() != 'dpop' ||
        !grant.split(' ').every(session.scope.split(' ').contains)) {
      throw StateError(
        'Approve the game publishing permissions in your browser.',
      );
    }
    final staging = await file.parent.createTemp('.oauth-');
    try {
      final candidate = File('${staging.path}/session.json');
      await candidate.writeAsString(
        await vault.seal(_purpose, jsonEncode(session.toJson())),
        flush: true,
      );
      await candidate.rename(file.path);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  @override
  Future<void> delete(String sub) async {
    if (await find(sub) != null) await file.delete();
  }
}

OAuthClient oauth(
  SessionFile store,
  Uri redirect, {
  OAuthStateStore? states,
  required http.Client transport,
  IdentityResolver? resolver,
  bool allowPrivateNetwork = false,
}) => OAuthClient(
  OAuthClientMetadata(
    clientId: store.clientId,
    clientName: 'Devolve CLI',
    clientUri: 'http://localhost',
    applicationType: 'native',
    redirectUris: [redirect.toString()],
    scope: store.grant,
    responseTypes: ['code'],
    grantTypes: ['authorization_code', 'refresh_token'],
    tokenEndpointAuthMethod: 'none',
  ),
  httpClient: DiscoveryClient(transport),
  identityResolver: resolver,
  allowPrivateNetwork: allowPrivateNetwork,
  stateStore: states,
  sessionStore: store,
);

Future<OAuthSession> login(
  SessionFile store,
  String handle, {
  OAuthClient Function(Uri, OAuthStateStore)? clientFactory,
  IdentityResolver? resolver,
  required FutureOr<void> Function(Uri) open,
  required http.Client transport,
}) async {
  final states = InMemoryOAuthStateStore();
  final callback = await OAuthLoopback.open(
    applicationName: 'Devolve CLI',
    accept: (uri) async {
      final state = await states.find(uri.queryParameters['state']!);
      final issuer = uri.queryParameters['iss']!;
      return state?.issuer?.replaceFirst(RegExp(r'/$'), '') ==
          issuer.replaceFirst(RegExp(r'/$'), '');
    },
  );
  try {
    final client =
        clientFactory?.call(callback.redirectUri, states) ??
        oauth(
          store,
          callback.redirectUri,
          states: states,
          resolver: resolver,
          transport: transport,
        );
    final url = await client.authorize(handle.replaceFirst(RegExp(r'^@'), ''));
    await open(url);
    return await client.callback(
      (await callback.callback.timeout(const Duration(minutes: 5))).toString(),
    );
  } finally {
    await callback.close();
  }
}

Map<String, String> identity(OAuthSession session) => {
  'did': session.sub,
  'pds': session.pds,
};

/// Web approval uses the node's ordinary OAuth flow. The browser binds the
/// callback with its cookie, and only this process holds the polling verifier.
Future<String> authorizeHostedPublishing({
  required http.Client client,
  required Uri appview,
  required String handle,
  required String did,
  required FutureOr<void> Function(Uri) open,
  Duration pollInterval = const Duration(seconds: 2),
  String invalidMessage = 'Invalid hosted-storage authorization.',
  String wrongAccountMessage =
      'Approve hosted storage with the account signed in to the CLI.',
  String incompleteMessage =
      'Hosted-storage authorization did not complete. Run preview again to approve the storage account.',
}) async {
  final random = Random.secure();
  final verifier = List.generate(
    32,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  final started = await readJson(
    client,
    appview
        .resolve('/auth/publisher/start')
        .replace(
          queryParameters: {
            'handle': handle,
            'format': 'json',
            'handoff': hashSecret(verifier),
          },
        ),
  );
  final id = started?['flow'];
  final url = started?['authorizationUrl'];
  final browser = url is String ? Uri.tryParse(url) : null;
  if (id is! String ||
      !RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(id) ||
      browser == null ||
      !browser.hasAuthority ||
      browser.userInfo.isNotEmpty ||
      browser.origin != appview.origin ||
      browser.path != '/auth/continue' ||
      browser.queryParameters['flow'] != id) {
    throw PublishingException(invalidMessage);
  }
  await open(browser);
  final poll = appview
      .resolve('/auth/result')
      .replace(queryParameters: {'flow': id});
  final until = DateTime.now().add(const Duration(minutes: 5));
  while (DateTime.now().isBefore(until)) {
    await Future<void>.delayed(pollInterval);
    final reply = await response(
      client,
      request('GET', poll, headers: {'authorization': 'Bearer $verifier'}),
      max: 8192,
    );
    if (reply.statusCode == 202) continue;
    final result = decode(reply);
    final session = result?['session'];
    if (reply.statusCode == 200 &&
        result?['did'] == did &&
        session is String &&
        RegExp(r'^pub_[A-Za-z0-9_-]{43}$').hasMatch(session) &&
        DateTime.tryParse(
              result?['expiresAt']?.toString() ?? '',
            )?.isAfter(DateTime.now()) ==
            true) {
      return session;
    }
    if (reply.statusCode == 200 && result?['did'] != did) {
      throw PublishingException(wrongAccountMessage);
    }
    break;
  }
  throw PublishingException(incompleteMessage);
}
