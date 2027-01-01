import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth_client/atproto_oauth_client.dart';
import 'package:devolve_oauth/devolve_oauth.dart';
import 'package:devolve_publishing/devolve_publishing.dart' as publishing;
import 'package:http/http.dart' as http;

import 'src/appview_store.dart';
import 'src/hub/hub_api.dart';
import 'src/hub/play_cache.dart';
import 'src/ident/credential_cipher.dart';
import 'src/ident/guest_identity.dart';
import 'src/ident/guest_repo.dart';
import 'src/ident/guest_session_signer.dart';
import 'src/ident/guest_tokens.dart';
import 'src/ident/player_oauth_games.dart';
import 'src/ident/player_service_auth.dart';
import 'src/listener_gates.dart';
import 'src/node_config.dart' show NodeConfig, NodeIdent;
import 'src/node_environment.dart';
import 'src/operator_sessions.dart';
import 'src/session_listener.dart';
import 'src/worker_internal_api.dart';

export 'package:devolve_oauth/devolve_oauth.dart';
export 'src/appview_store.dart';
export 'src/game_authority_accounts.dart';
export 'src/authority_store.dart';
export 'src/hub/dag_cbor.dart';
export 'src/hub/firehose.dart';
export 'src/hub/hub_api.dart';
export 'src/ident/credential_cipher.dart';
export 'src/ident/guest_identity.dart';
export 'src/ident/guest_repo.dart';
export 'src/ident/guest_session_signer.dart';
export 'src/ident/guest_tokens.dart';
export 'src/listener_gates.dart';
export 'src/node_config.dart';
export 'src/node_environment.dart' show loadNodeConfig;
export 'src/operator_sessions.dart';
export 'src/policy_store.dart' show RealtimeGrantLimitException;
export 'src/session_listener.dart';
export 'src/worker_internal_api.dart';

/// A started AppView process: the HTTP listener plus background handles that
/// must be closed on shutdown.
class NodeProcess {
  NodeProcess({
    required this.listener,
    this.ident,
    this.repoWriter,
    this.hub,
    this.resolverClient,
  });

  final SessionListener listener;
  final GuestIdentityApi? ident;
  final GuestRepoWriter? repoWriter;
  final GamesHub? hub;
  final SafeHttpClient? resolverClient;

  int get port => listener.port;
}

/// Wires the Devolve AppView (`apps/appview`) from a validated [config]:
/// SQLite [AppViewStore], ATProto OAuth provider, guest identity ladder,
/// firehose games hub, and HTTP [SessionListener].
Future<NodeProcess> startNode(
  NodeConfig config, {
  Map<String, String>? environment,
}) async {
  final env = loadRuntimeEnvironment(environment ?? Platform.environment);
  final rawOperatorOrigin = env['OPERATOR_WEB_ORIGIN']?.trim() ?? '';
  final operatorOrigin = rawOperatorOrigin.isEmpty
      ? null
      : Uri.tryParse(rawOperatorOrigin);
  if (rawOperatorOrigin.isNotEmpty &&
      (operatorOrigin == null ||
          !operatorOrigin.isScheme('https') ||
          operatorOrigin.host.isEmpty ||
          operatorOrigin.userInfo.isNotEmpty ||
          operatorOrigin.origin != rawOperatorOrigin)) {
    throw const FormatException(
      'OPERATOR_WEB_ORIGIN must be a bare HTTPS origin.',
    );
  }
  final dataDir = Directory(config.dataDir);
  if (!await dataDir.exists()) {
    await dataDir.create(recursive: true);
  }
  if (File('${config.dataDir}/rooms.db').existsSync()) {
    throw const FormatException(
      'Legacy rooms.db found. Run node split-store before starting AppView.',
    );
  }
  final store = AppViewStore.open(
    '${config.dataDir}/identity.db',
    policyPath: env['MODERATION_DB'] ?? '${config.dataDir}/policy.db',
    directoryPath: '${config.dataDir}/directory.db',
  );
  final trustedProxies = config.trustedProxies.toSet();
  final tokens = GuestSessionSigner(utf8.encode(config.nodeSecret));

  final NodeIdent? identConfig = config.ident;
  GuestIdentityApi? ident;
  GuestRepoWriter? repoWriter;
  GamesHub? hub;
  HttpGuestAccountHost? guestHost;
  GuestTokenIssuer? guestTokenIssuer;

  AtprotoAuthProvider? atproto;
  SafeHttpClient? resolverClient;
  PlayerOAuthGames? playerOAuthGames;
  final atprotoConfig = config.auth.atprotoEnabled ? config.auth.atproto : null;
  if (atprotoConfig != null) {
    final rawJwks = env['OAUTH_CLIENT_JWKS_JSON']?.trim() ?? '';
    if (rawJwks.isEmpty) {
      throw const FormatException(
        'Set OAUTH_CLIENT_JWKS_FILE or OAUTH_CLIENT_JWKS_JSON.',
      );
    }
    final dynamic decodedJwks;
    try {
      decodedJwks = jsonDecode(rawJwks);
    } on FormatException {
      throw const FormatException('OAUTH_CLIENT_JWKS_JSON must be valid JSON');
    }
    if (decodedJwks is! Map<String, dynamic>) {
      throw const FormatException(
        'OAUTH_CLIENT_JWKS_JSON must be a JSON object',
      );
    }
    final keys = ClientKeys.fromJwk(decodedJwks);
    resolverClient = SafeHttpClient();
    final resolver = NodeAtprotoResolver(
      entrywayUrl: atprotoConfig.entrywayUrl,
      plcDirectoryUrl: atprotoConfig.plcDirectoryUrl,
      httpClient: resolverClient,
    );
    playerOAuthGames = PlayerOAuthGames.fromNetwork(
      store,
      resolver,
      resolverClient,
    );
    atproto = AtprotoAuthProvider(
      publicBaseUrl: config.publicBaseUrl,
      keys: keys,
      clientName: atprotoConfig.clientName,
      identityResolver: resolver,
      repoWriteScope: config.publishEvents.enabled,
      mintSession: (did, handle) =>
          tokens.mintGuestSession(did, handle: handle, guest: false),
      guestResume: identConfig?.linkBlueskyGuests == true
          ? (did) async {
              final api = ident;
              if (api == null) return null;
              return api.resumeLinkedGuest(did);
            }
          : null,
    );
  }

  if (identConfig != null) {
    final cipher = CredentialCipher.fromEnvironment(environment: env);
    final rawTicketSecret =
        (env['PLAY_TICKET_SECRET'] ?? env['WORKER_SESSION_KEY'] ?? '').trim();
    if (config.publicBaseUrl.startsWith('https://') &&
        rawTicketSecret.isNotEmpty &&
        rawTicketSecret.length < 32) {
      throw const FormatException(
        'PLAY_TICKET_SECRET must be at least 32 characters in production',
      );
    }
    repoWriter = GuestRepoWriter(pdsUrl: Uri.parse(identConfig.pdsUrl));
    guestHost = HttpGuestAccountHost(
      pdsUrl: Uri.parse(identConfig.pdsUrl),
      serviceKey: identConfig.serviceKey,
    );
    guestTokenIssuer = GuestTokenIssuer(
      repo: repoWriter,
      cipher: cipher,
      adminPassword: identConfig.serviceKey,
      requireAppPassword: config.publicBaseUrl.startsWith('https://'),
      log: (message) => stderr.writeln('devolve-server: ident: $message'),
    );
    ident = GuestIdentityApi(
      tokens: tokens,
      store: store,
      guests: guestHost,
      publicBaseUrl: config.publicBaseUrl,
      handleDomain: identConfig.handleDomain,
      nonceTtl: Duration(seconds: identConfig.nonceTtlSeconds),
      sessionTtl: Duration(seconds: identConfig.sessionTtlSeconds),
      throttle: IpThrottle(
        maxPerWindow: config.limits.connectionsPerIpPerMinute,
      ),
      trustedProxies: trustedProxies,
      allowedOrigins: config.allowedOrigins,
      cipher: cipher,
      linkEnabled: identConfig.linkBlueskyGuests,
      allowUnchallengedGuests: identConfig.allowUnchallengedGuests,
      accountCreationThrottle: IpThrottle(
        maxPerWindow: 5,
        window: const Duration(hours: 1),
        ipv6PrefixBits: 48,
      ),
      challengeVerifier: _challengeVerifierFromEnvironment(env),
      playTicketSecret: rawTicketSecret.isEmpty ? null : rawTicketSecret,
      tokenIssuer: guestTokenIssuer,
    );
  }

  final workerTokens = parseWorkerInternalTokens(
    env,
    isProduction: config.publicBaseUrl.startsWith('https://'),
  );
  final secretToken = env['PUBLISHER_AUTHORITY_TOKEN'];
  final operatorToken = env['OPERATOR_AUTHORITY_TOKEN'];
  if (operatorToken != null && operatorToken == secretToken) {
    throw const FormatException(
      'Use separate operator and publisher authority tokens.',
    );
  }
  Future<Map<String, dynamic>> Function(Map<String, dynamic>)? authorityRoute(
    String role,
    String? token,
    String route,
  ) {
    final configured = env['${role}_AUTHORITY_URL'];
    if (token == null && configured == null) return null;
    final origin = Uri.tryParse(
      configured ?? env['PUBLISHER_AUTHORITY_URL'] ?? '',
    );
    if (token == null ||
        token.trim() != token ||
        token.length < 32 ||
        workerTokens.containsValue(token) ||
        origin == null ||
        origin.host.isEmpty ||
        origin.userInfo.isNotEmpty ||
        origin.hasQuery ||
        origin.hasFragment ||
        !{'', '/'}.contains(origin.path) ||
        !(origin.scheme == 'https' ||
            (origin.scheme == 'http' &&
                {'127.0.0.1', '::1'}.contains(origin.host)))) {
      throw FormatException(
        'Set ${role}_AUTHORITY_URL and a separate ${role}_AUTHORITY_TOKEN.',
      );
    }
    return (body) async {
      final client = http.Client();
      try {
        return (await publishing.readJson(
          client,
          origin.resolve(route),
          method: 'POST',
          headers: {'authorization': 'Bearer $token'},
          body: body,
        ))!;
      } finally {
        client.close();
      }
    };
  }

  final lookupAuthority = authorityRoute(
    'PUBLISHER',
    secretToken,
    '/internal/publisher/game-authority',
  );

  final hubConfig = config.hub;
  // A name in `hub.analytics.runtimeNodes` that has no worker token can never
  // authenticate: every day would read `partial` for a runtime that could
  // never report. Fail at startup instead, as an unknown name in
  // WORKER_HTTP_SCOPES does.
  if (hubConfig?.runtimeNodes case final nodes?) {
    final unknown = [
      for (final node in nodes)
        if (!workerTokens.containsKey(node)) node,
    ];
    if (unknown.isNotEmpty) {
      throw FormatException(
        'hub.analytics.runtimeNodes names nodes with no worker token: '
        '${unknown.join(', ')}',
      );
    }
  }
  if (hubConfig != null) {
    final firehose = Uri.parse(hubConfig.firehoseUrl);
    final source = Uri.parse(
      identConfig?.pdsUrl ??
          firehose
              .replace(
                scheme: firehose.scheme == 'wss' ? 'https' : 'http',
                path: '/',
                query: '',
                fragment: '',
              )
              .toString(),
    );
    ({
      Uri pdsUrl,
      String identifier,
      String appPassword,
      Uri siteUrl,
      Duration graceWindow,
    })?
    announcerSettings;
    final announcerCfg = hubConfig.announcer;
    if (announcerCfg != null) {
      final password =
          (announcerCfg.appPassword ?? env['ANNOUNCER_APP_PASSWORD'] ?? '')
              .trim();
      if (password.isEmpty) {
        resolverClient?.close();
        await ident?.close();
        await repoWriter?.close();
        store.close();
        throw const FormatException(
          'Set ANNOUNCER_APP_PASSWORD, ANNOUNCER_APP_PASSWORD_FILE, or hub.announcer.appPassword.',
        );
      }
      announcerSettings = (
        pdsUrl: Uri.parse(announcerCfg.pdsUrl),
        identifier: announcerCfg.identifier,
        appPassword: password,
        siteUrl: Uri.parse(announcerCfg.siteUrl),
        graceWindow: Duration(seconds: announcerCfg.graceSeconds),
      );
    }
    hub = GamesHub.open(
      store: store,
      firehoseUrl: firehose,
      purgeTags: playCacheSender(env),
      source: source,
      entryway: atprotoConfig == null
          ? source
          : Uri.parse(atprotoConfig.entrywayUrl),
      jetstreamUrl: hubConfig.jetstreamUrl == null
          ? null
          : Uri.parse(hubConfig.jetstreamUrl!),
      jetstreamInitialRewind: Duration(
        seconds: hubConfig.jetstreamRewindSeconds,
      ),
      plcDirectoryUrl:
          atprotoConfig?.plcDirectoryUrl ?? 'https://plc.directory',
      announcerConfig: announcerSettings,
      docsUrl: hubConfig.docsUrl,
      siteUrl: (env['HUB_SITE_URL'] ?? '').trim().isNotEmpty
          ? Uri.parse(env['HUB_SITE_URL']!.trim())
          : announcerSettings?.siteUrl,
      allowPrivateNetwork: !config.publicBaseUrl.startsWith('https://'),
      allowedOrigins: config.allowedOrigins,
      // With `hub.analytics.enabled: false` no analytics database is opened:
      // no collector, no rollups, nothing stored. The play-event and both
      // analytics queries answer 503, and the internal worker play/runtime
      // routes are 404. The directory is unaffected.
      analyticsPath: hubConfig.analyticsEnabled
          ? '${config.dataDir}/analytics.db'
          : null,
      runtimeNodes: hubConfig.runtimeNodes?.toSet(),
      authorityDid: lookupAuthority == null
          ? null
          : (game) async {
              final response = await lookupAuthority({
                'scope': 'g/${game.did}/${game.rkey}',
              });
              return response['authorityDid'] as String?;
            },
      log: (message) => stderr.writeln('devolve-server: hub: $message'),
    );
  }

  // Play events are accepted only when both a hub (to verify the build is
  // published) and an analytics store exist; otherwise the route is absent.
  final playIngest = hub?.analytics == null
      ? null
      : PlayEventIngest(
          store: hub!.analytics!,
          isPublishedBuild: hub.directory.isPublishedBuild,
          log: (message) => stderr.writeln('devolve-server: hub: $message'),
        );
  final analytics = hub?.analytics;
  final runtimeIngest = analytics == null
      ? null
      : RuntimeSampleIngest(store: analytics);
  final workerInternal = workerTokens.isEmpty
      ? null
      : WorkerInternalApi(
          store: store,
          workerTokens: workerTokens,
          runtimeNodes: hubConfig?.runtimeNodes,
          playEvents: playIngest,
          runtimeSamples: runtimeIngest,
        );

  final publicUri = Uri.parse(config.publicBaseUrl);
  final gateway = Uri.tryParse(env['GAME_ORIGIN']?.trim() ?? '');
  final gatewayConfigured =
      gateway != null &&
      gateway.host.isNotEmpty &&
      gateway.userInfo.isEmpty &&
      !gateway.hasQuery &&
      !gateway.hasFragment &&
      {'', '/'}.contains(gateway.path) &&
      (gateway.scheme == 'https' ||
          (publicUri.scheme == 'http' &&
              gateway.scheme == 'http' &&
              {'127.0.0.1', '::1', 'localhost'}.contains(gateway.host))) &&
      gateway.origin != publicUri.origin;

  final listener = SessionListener(
    hostingDiscovery: gatewayConfigured
        ? () async {
            final client = http.Client();
            try {
              final document = await publishing.hostServices(
                client,
                gateway,
                [],
              );
              final origins = document['origins'];
              if (document['version'] != 1 || origins is! Map) {
                throw const FormatException(
                  'Invalid Game CDN discovery document.',
                );
              }
              return {
                'service': document['service'],
                'version': 1,
                'origins': {
                  'gateway': gateway.origin,
                  'appview': publicUri.origin,
                  for (final key in ['publisher', 'storagePds', 'realtime'])
                    if (origins[key] is String) key: origins[key],
                },
                'services': document['services'],
              };
            } finally {
              client.close();
            }
          }
        : null,
    operatorHttp: authorityRoute(
      'OPERATOR',
      operatorToken,
      '/internal/operator/worker-http',
    ),
    publisherSecret: authorityRoute(
      'PUBLISHER',
      secretToken,
      '/internal/publisher/secret',
    ),
    store: store,
    throttle: IpThrottle(maxPerWindow: config.limits.connectionsPerIpPerMinute),
    trustedProxies: trustedProxies,
    allowedOrigins: config.allowedOrigins,
    atproto: atproto,
    ident: ident,
    playerOAuthGames: playerOAuthGames,
    playerServiceAuth: PlayerServiceAuth(
      origin: Uri.parse(config.publicBaseUrl),
      store: store,
      tokens: tokens,
    ),
    hub: hub?.api,
    analytics: hub?.rollup,
    playIngest: playIngest,
    workerInternal: workerInternal,
    browserReporting: hubConfig?.browserReporting ?? true,
    playEventsProxySecret: env['PLAY_EVENTS_PROXY_SECRET']?.trim(),
    operatorSessions: OperatorSessions(config.adminDids),
    operatorWebOrigin: operatorOrigin,
  );
  await listener.start(
    port: config.listen.port,
    address: config.listen.address,
  );
  return NodeProcess(
    listener: listener,
    ident: ident,
    repoWriter: repoWriter,
    hub: hub,
    resolverClient: resolverClient,
  );
}

/// Stops an AppView process started by [startNode].
Future<void> stopNode(NodeProcess node) async {
  final store = node.listener.store;
  await node.listener.close();
  node.resolverClient?.close();
  await node.hub?.close();
  await node.ident?.close();
  await node.repoWriter?.close();
  store.close();
}

/// Optional provider-agnostic bot-challenge verifier configured via
/// `CHALLENGE_VERIFY_URL` + `CHALLENGE_SECRET_KEY`.
Future<bool> Function(String token, String clientIp)?
_challengeVerifierFromEnvironment(Map<String, String> env) {
  final url = env['CHALLENGE_VERIFY_URL']?.trim() ?? '';
  final secret = env['CHALLENGE_SECRET_KEY']?.trim() ?? '';
  if (url.isEmpty || secret.isEmpty) return null;
  final endpoint = Uri.parse(url);
  return (String token, String clientIp) async {
    final client = HttpClient();
    try {
      final req = await client
          .postUrl(endpoint)
          .timeout(const Duration(seconds: 5));
      req.headers.contentType = ContentType.json;
      req.write(
        jsonEncode({'secret': secret, 'response': token, 'remoteip': clientIp}),
      );
      final res = await req.close().timeout(const Duration(seconds: 5));
      if (res.statusCode != 200) {
        await res.drain<void>();
        return false;
      }
      final bytes = <int>[];
      await for (final chunk in res.timeout(const Duration(seconds: 5))) {
        bytes.addAll(chunk);
        if (bytes.length > 64 * 1024) return false;
      }
      final parsed = jsonDecode(utf8.decode(bytes));
      return parsed is Map && parsed['success'] == true;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  };
}
