import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:devolve_oauth/devolve_oauth.dart';
import 'package:devolve_publishing/devolve_publishing.dart'
    show catalogCollection, isGameKey, validDid, PublishingException;

import 'appview_store.dart';
import 'hub/hub_api.dart';
import 'ident/guest_identity.dart';
import 'ident/player_oauth_games.dart';
import 'ident/player_service_auth.dart';
import 'listener_gates.dart'
    show
        IpThrottle,
        OriginGate,
        applyCorsHeaders,
        rateLimitBucketForIp,
        resolveClientIp;
import 'operator_sessions.dart';
import 'policy_store.dart' show PolicyStore, RealtimeGrantLimitException;
import 'worker_internal_api.dart';
import 'worker_http_controls.dart';

/// HTTP listener for the Devolve AppView (`apps/appview`):
///
/// - `GET /health` — liveness check,
/// - `/v1/games*`, `/v1/sessions`, `/v1/activity`, `/hub/*` — read-only
///   firehose directory ([HubApi]),
/// - `/oauth/client.json`, `/oauth/jwks.json`, `/auth/start`,
///   `/auth/callback`, `/auth/result` — ATProto OAuth ([AtprotoAuthProvider]),
/// - `/ident/*` — guest device accounts & recovery ([GuestIdentityApi]).
class SessionListener {
  SessionListener({
    required this.store,
    required this.throttle,
    this.atproto,
    this.ident,
    this.playerServiceAuth,
    this.playerOAuthGames,
    this.hub,
    this.hostingDiscovery,
    this.analytics,
    this.playIngest,
    this.workerInternal,
    this.publisherSecret,
    this.operatorHttp,
    this.authenticatePublisher,
    this.operatorWebOrigin,
    this.browserReporting = true,
    this.playEventsProxySecret,
    OperatorSessions? operatorSessions,
    this.trustedProxies = const {},
    List<String> allowedOrigins = const [],
    IpThrottle? authThrottle,
    IpThrottle? readThrottle,
    IpThrottle? playEventThrottle,
  }) : operatorSessions = operatorSessions ?? OperatorSessions(const []),
       originGate = OriginGate(allowedOrigins),
       authThrottle = authThrottle ?? IpThrottle(maxPerWindow: 20),
       readThrottle = readThrottle ?? IpThrottle(maxPerWindow: 120),
       playEventThrottle = playEventThrottle ?? IpThrottle(maxPerWindow: 600);

  final AppViewStore store;
  final IpThrottle throttle;
  final IpThrottle authThrottle;
  final IpThrottle readThrottle;

  /// Per-IP limit on the public play-event ingest. Generous: a page that
  /// plays normally sends a handful of batches a minute.
  final IpThrottle playEventThrottle;

  /// Optional shared secret authenticating `POST /v1/play-events` forwarded
  /// by the Game CDN so it can supply an HMAC-derived `X-Devolve-Client-Key`
  /// without exposing raw player IPs to AppView.
  final String? playEventsProxySecret;
  final OriginGate originGate;
  final AtprotoAuthProvider? atproto;
  final GuestIdentityApi? ident;
  final PlayerServiceAuth? playerServiceAuth;
  final PlayerOAuthGames? playerOAuthGames;
  final HubApi? hub;
  final Future<Map<String, dynamic>> Function()? hostingDiscovery;
  final CatalogRollup? analytics;

  /// The browser play-event collector, when configured.
  final PlayEventIngest? playIngest;
  final WorkerInternalApi? workerInternal;
  final Future<Map<String, dynamic>> Function(
    Map<String, dynamic>,
  )? publisherSecret,
      operatorHttp;
  final FutureOr<String?> Function(HttpRequest request)? authenticatePublisher;

  /// Whether the game shell may report play events
  /// (`hub.analytics.browserReporting`, default `true`). Announced on
  /// `GET /v1/moderation`, the only call the gateway makes to AppView
  /// before it renders a published game, so the gateway can omit the
  /// shell's telemetry attributes and the page never posts at all.
  final bool browserReporting;
  final OperatorSessions operatorSessions;
  final Uri? operatorWebOrigin;
  final Set<String> trustedProxies;

  HttpServer? _http;
  bool _closed = false;

  int get port => _http!.port;

  Future<void> start({int port = 8787, Object address = '0.0.0.0'}) async {
    final server = _http = await HttpServer.bind(address, port, shared: false);
    server.listen(_request, onError: (Object _) {});
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _http?.close(force: true);
    atproto?.close();
    playerServiceAuth?.close();
  }

  int _playerRepoRequests = 0;
  static final _playerMetadataPath = RegExp(
    r'^/oauth/player/([a-f0-9]{64})\.json$',
  );

  Future<void> _request(HttpRequest request) async {
    try {
      final path0 = request.uri.path;
      if (path0 == '/.well-known/devolve-hosting') {
        if (request.method != 'GET' && request.method != 'HEAD') {
          request.response.headers.set(HttpHeaders.allowHeader, 'GET, HEAD');
          await _jsonNoStore(request, 405, {'error': 'method_not_allowed'});
          return;
        }
        final ip = resolveClientIp(request, trustedProxies: trustedProxies);
        if (!readThrottle.allow(ip)) {
          await _jsonNoStore(request, 429, {'error': 'rate_limited'});
          return;
        }
        final Map<String, dynamic>? document;
        try {
          document = await hostingDiscovery?.call();
        } catch (_) {
          await _jsonNoStore(request, 503, {
            'error': 'hosting_discovery_unavailable',
          });
          return;
        }
        await _jsonNoStore(
          request,
          document == null ? 503 : 200,
          document ?? {'error': 'game_origin_not_configured'},
        );
        return;
      }
      if (path0 == '/ident/logout') {
        await _logoutPlayer(request);
        return;
      }
      if (playerServiceAuth case final auth?) {
        if (path0 == '/.well-known/did.json' && request.method == 'GET') {
          await _jsonNoStore(request, 200, auth.didDocument);
          return;
        }
        if (path0 == '/ident/service-auth' || path0 == '/ident/publisher-service-auth') {
          await _playerServiceExchange(request, auth);
          return;
        }
      }
      if (path0 == '/health' && request.method == 'GET') {
        request.response.statusCode = 200;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"ok":true}');
        await request.response.close();
        return;
      }
      if (path0 == '/v1/play-events') {
        await _playEvents(request);
        return;
      }
      if (path0 == '/v1/games' ||
          path0.startsWith('/v1/games/') ||
          path0 == '/v1/activity' ||
          ((path0 == '/v1/worlds' || path0 == '/v1/sessions') &&
              (request.method == 'GET' || request.method == 'OPTIONS')) ||
          path0 == '/hub' ||
          path0.startsWith('/hub/')) {
        if (request.method != 'OPTIONS') {
          final ip = resolveClientIp(request, trustedProxies: trustedProxies);
          if (!readThrottle.allow(ip)) {
            await _plainError(
              request,
              429,
              'quota_exceeded',
              'too many requests',
            );
            return;
          }
        }
        if (hub != null && await hub!.handle(request)) return;
        await _plainError(request, 404, 'not_found', 'unknown route');
        return;
      }
      if (path0 == '/v1/moderation' && request.method == 'GET') {
        final did = request.uri.queryParameters['did'];
        final game = request.uri.queryParameters['game'];
        final prefix = 'at://$did/$catalogCollection/';
        if (did == null ||
            !validDid(did) ||
            (game != null &&
                (!game.startsWith(prefix) ||
                    !isGameKey(game.substring(prefix.length))))) {
          await _plainError(
            request,
            400,
            'invalid_request',
            'Invalid DID or game.',
          );
          return;
        }
        final blocked =
            store.isDidBlocked(did) ||
            (game != null && store.isGameBlocked(game));
        await _jsonNoStore(request, 200, {
          'blocked': blocked,
          if (!blocked &&
              game != null &&
              request.uri.queryParameters['catalog'] == '1')
            'catalogCid': ?hub?.directory.catalogCid(game),
          // Read by the gateway on every published-game render. Present so
          // an operator can turn browser reporting off without redeploying
          // the gateway; absent (an older AppView) leaves it on.
          'browserReporting': browserReporting,
        });
        return;
      }
      if (path0 == '/v1/publisher/session' && request.method == 'DELETE') {
        final auth = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
        if (!RegExp(r'^Bearer pub_[A-Za-z0-9_-]{43}$').hasMatch(auth)) {
          await _plainError(request,401,'unauthorized','Publisher session required.');
        } else {
          store.revokePublisher(auth);
          await _jsonNoStore(request,200,{'ok':true});
        }
        return;
      }
      if (path0 == '/v1/publisher/realtime') {
        await _publisherRealtime(request);
        return;
      }
      if (path0 == '/v1/publisher/analytics') {
        await _publisherAnalytics(request);
        return;
      }
      if (path0.startsWith('/operator/')) {
        final auth = request.headers.value(HttpHeaders.authorizationHeader);
        final token = auth != null && auth.startsWith('Bearer ')
            ? auth.substring(7)
            : '';
        final actor = operatorSessions.actor(token);
        if (actor == null) {
          if (request.method != 'GET') stderr.writeln('Operator write rejected: invalid session');
          await _plainError(
            request,
            401,
            'unauthorized',
            'operator login required',
          );
        } else if (path0 == '/operator/worker-http') {
          await _operatorHttp(request, token);
        } else if (path0 == '/operator/moderation') {
          await _operatorModeration(request,actor);
        } else if (path0 == '/operator/realtime') {
          await _operatorRealtime(request,actor);
        } else if (path0 == '/operator/curation') {
          await _operatorCuration(request,actor);
        } else if (path0 == '/operator/analytics' && request.method == 'GET') {
          await _operatorAnalytics(request);
        } else if (path0 == '/operator/session') {
          if (request.method == 'GET') {
            await _jsonNoStore(request, 200, {'did': actor});
          } else if (request.method == 'DELETE') {
            operatorSessions.revoke(token);
            await _jsonNoStore(request, 200, {'ok': true});
          } else {
            await _plainError(
              request,
              405,
              'method_not_allowed',
              'Use GET or DELETE.',
            );
          }
        } else {
          await _plainError(request, 404, 'not_found', 'unknown route');
        }
        return;
      }
      if (path0.startsWith('/internal/worker/')) {
        if (workerInternal != null && await workerInternal!.handle(request)) {
          return;
        }
        await _plainError(request, 404, 'not_found', 'unknown route');
        return;
      }
      if (path0 == '/ident' || path0.startsWith('/ident/')) {
        if (ident != null && await ident!.handle(request)) return;
        await _plainError(request, 404, 'not_found', 'unknown route');
        return;
      }
      if (await _authRoutes(request)) return;
      await _plainError(request, 404, 'not_found', 'unknown route');
    } catch (_) {
      try {
        await _plainError(request, 500, 'internal', 'internal error');
      } catch (_) {}
    }
  }

  Future<void> _logoutPlayer(HttpRequest request) async {
    applyCorsHeaders(request, originGate);
    if (request.method == 'OPTIONS') {
      request.response.headers.set('Access-Control-Allow-Methods', 'POST');
      request.response.headers.set(
        'Access-Control-Allow-Headers',
        'Authorization, Content-Type',
      );
      request.response.statusCode = 204;
      await request.response.close();
      return;
    }
    if (request.method != 'POST') {
      return _jsonNoStore(request, 405, {'error': 'method_not_allowed'});
    }
    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!authThrottle.allow(ip)) {
      return _jsonNoStore(request, 429, {'error': 'rate_limited'});
    }
    final signer = ident?.tokens ?? playerServiceAuth?.tokens;
    final header = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final token = header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    final now = ident?.clock().toUtc() ?? DateTime.now().toUtc();
    final session = signer?.verifyGuestSession(token, now: now).session;
    // OAuth-only listeners can have a repository grant without guest auth.
    final repo = atproto?.playerRepository(token);
    if (session == null && repo == null) {
      return _jsonNoStore(request, 401, {'error': 'unauthorized'});
    }
    final expiry = max(
      session?.expiresAt ?? 0,
      repo?.expiresAt.millisecondsSinceEpoch ?? 0,
    );
    store.revokePlayerSession(token, expiry, now);
    atproto?.closePlayerRepository(token);
    await _jsonNoStore(request, 200, {'ok': true});
  }

  Future<void> _playerServiceExchange(HttpRequest request, PlayerServiceAuth auth) async {
    applyCorsHeaders(request, originGate);
    request.response.headers.set('Cache-Control', 'no-store');
    if (request.method == 'OPTIONS') {
      request.response.headers.set('Access-Control-Allow-Methods', 'POST');
      request.response.headers.set('Access-Control-Allow-Headers', 'Authorization, Content-Type');
      request.response.statusCode = 204;
      await request.response.close();
    } else if (request.method != 'POST') {
      await _plainError(request, 405, 'method_not_allowed', 'Use POST.');
    } else if (!authThrottle.allow(resolveClientIp(request, trustedProxies: trustedProxies))) {
      await _plainError(request, 429, 'quota_exceeded', 'Too many sign-in attempts.');
    } else {
      final session = await auth.exchange(request.headers.value('Authorization') ?? '', publisher: request.uri.path == '/ident/publisher-service-auth');
      if (session == null) {
        await _plainError(request, 401, 'unauthorized', 'Invalid, expired or used service authorization.');
      } else {
        await _jsonNoStore(request, 200, session);
      }
    }
  }

  Future<bool> _authRoutes(HttpRequest request) async {
    final path = request.uri.path;
    final provider = atproto;
    if (path.startsWith('/auth/player/repo/') ||
        (path == '/auth/result' && request.method == 'OPTIONS')) {
      await _playerRepository(request, provider);
      return true;
    }
    final scopedClient = _playerMetadataPath.firstMatch(path);
    if ((path == '/oauth/client.json' ||
            path == '/oauth/player.json' ||
            scopedClient != null) &&
        request.method == 'GET') {
      final ip = resolveClientIp(request, trustedProxies: trustedProxies);
      if (!readThrottle.allow(ip)) {
        return _plainErrorBool(
          request,
          429,
          'quota_exceeded',
          'too many requests',
        );
      }
      if (provider == null) {
        return _plainErrorBool(
          request,
          404,
          'not_found',
          'atproto auth disabled',
        );
      }
      final playerClient = scopedClient == null
          ? null
          : playerOAuthGames?.lookup(scopedClient[1]!);
      if (scopedClient != null && playerClient == null) {
        return _plainErrorBool(request, 404, 'not_found',
            'Unknown player OAuth client.');
      }
      await _jsonNoStore(
        request,
        200,
        provider.clientMetadata(
          sdkPlayer: path == '/oauth/player.json',
          playerClient: playerClient,
        ),
      );
      return true;
    }
    if (path == '/oauth/jwks.json' && request.method == 'GET') {
      final ip = resolveClientIp(request, trustedProxies: trustedProxies);
      if (!readThrottle.allow(ip)) {
        return _plainErrorBool(
          request,
          429,
          'quota_exceeded',
          'too many requests',
        );
      }
      if (provider == null) {
        return _plainErrorBool(
          request,
          404,
          'not_found',
          'atproto auth disabled',
        );
      }
      await _jsonNoStore(request, 200, provider.publicJwks());
      return true;
    }
    if ((path == '/auth/start' ||
            path == '/auth/player/start' ||
            path == '/auth/publisher/start' ||
            path == '/auth/operator/start' ||
            path == '/auth/publisher-secret/start') &&
        request.method == 'GET') {
      if (provider == null) {
        return _plainErrorBool(
          request,
          404,
          'not_found',
          'atproto auth disabled',
        );
      }
      await _authStart(request, provider);
      return true;
    }
    if (path == '/auth/continue' && request.method == 'GET') {
      final ip = resolveClientIp(request, trustedProxies: trustedProxies);
      if (!authThrottle.allow(ip)) {
        return _plainErrorBool(
          request,
          429,
          'quota_exceeded',
          'too many attempts',
        );
      }
      if (provider == null) {
        return _plainErrorBool(
          request,
          404,
          'not_found',
          'atproto auth disabled',
        );
      }
      await _authContinue(request, provider);
      return true;
    }
    if (path == '/auth/callback' && request.method == 'GET') {
      final ip = resolveClientIp(request, trustedProxies: trustedProxies);
      if (!authThrottle.allow(ip)) {
        return _plainErrorBool(
          request,
          429,
          'quota_exceeded',
          'too many attempts',
        );
      }
      if (provider == null) {
        return _plainErrorBool(
          request,
          404,
          'not_found',
          'atproto auth disabled',
        );
      }
      await _authCallback(request, provider);
      return true;
    }
    if (path == '/publisher/secret' && request.method == 'POST') {
      final id = request.uri.queryParameters['flow'] ?? '';
      if (publisherSecret == null ||
          provider == null ||
          provider.flowFor(id)?.publisherSecret != true) {
        return _plainErrorBool(
          request,
          403,
          'forbidden',
          'Publisher authorization required.',
        );
      }
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      final flow = provider.result(
        id,
        requireBrowserSecret: true,
        handoffVerifier: auth?.startsWith('Bearer ') == true
            ? auth!.substring(7)
            : null,
        operatorCode: request.headers.value('X-Devolve-Publisher-Code'),
      );
      if (flow?['purpose'] != 'publisher-secret' || flow?['did'] is! String) {
        return _plainErrorBool(
          request,
          403,
          'forbidden',
          'Publisher authorization required.',
        );
      }
      final body = await _readBoundedJson(request, 16384);
      if (body == null || body['publisher'] != flow!['did']) {
        return _plainErrorBool(
          request,
          403,
          'publisher_mismatch',
          'Use the account signed in to the CLI.',
        );
      }
      try {
        await _jsonNoStore(
          request,
          200,
          await publisherSecret!({...body, 'publisher': flow['did']}),
        );
      } on PublishingException catch (e) {
        return _plainErrorBool(
          request,
          e.status ?? 503,
          'secret_command_failed',
          'The authority rejected the secret command.',
        );
      }
      return true;
    }
    if (path == '/auth/result' && request.method == 'GET') {
      final ip = resolveClientIp(request, trustedProxies: trustedProxies);
      if (!readThrottle.allow(ip)) {
        return _plainErrorBool(
          request,
          429,
          'quota_exceeded',
          'too many requests',
        );
      }
      if (provider == null) {
        return _plainErrorBool(
          request,
          404,
          'not_found',
          'atproto auth disabled',
        );
      }
      final authorization = request.headers.value(
        HttpHeaders.authorizationHeader,
      );
      final id = request.uri.queryParameters['flow'] ?? '';
      final cookie = _readOauthCookie(request, provider);
      if (provider.flowFor(id)?.publisherSecret == true) {
        return _plainErrorBool(
          request,
          403,
          'forbidden',
          'Use the publisher secret endpoint.',
        );
      }
      final pending = provider.flowFor(id);
      final operator = pending?.operator == true;
      final sdkPlayer = pending?.playerReturn != null;
      final flow = provider.result(
        id,
        browserSecret: cookie,
        operatorCode: request.headers.value(
          sdkPlayer ? 'X-Devolve-Player-Code' : 'X-Devolve-Operator-Code',
        ),
        requireBrowserSecret: true,
        handoffVerifier: authorization?.startsWith('Bearer ') == true
            ? authorization!.substring(7)
            : null,
      );
      if (flow == null) {
        await _jsonNoStore(request, 202, {'status': 'pending'});
      } else if (pending?.publisher == true && flow['status'] == 'ok' && flow['purpose'] == 'publisher') {
        final did = flow['did'] as String;
        if (!validDid(did) || store.isDidBlocked(did) || (did.startsWith('did:web:') && !store.isDidWebApproved(did))) {
          await _plainError(request,403,'forbidden','Publisher unavailable.');
        } else {
          await _jsonNoStore(request,200,store.issuePublisher(did));
        }
      } else if (operator && flow['status'] == 'ok') {
        final session = operatorSessions.issue(flow['did'] as String);
        if (session == null) {
          await _plainError(
            request,
            403,
            'forbidden',
            'DID is not an operator',
          );
        } else {
          await _jsonNoStore(request, 200, session);
        }
      } else if (flow['status'] == 'ok') {
        if (!sdkPlayer) _clearOauthCookie(request.response, provider);
        await _jsonNoStore(request, 200, flow);
      } else if ((flow['error'] as Map?)?['code'] == 'browser_mismatch') {
        await _jsonNoStore(request, 403, flow);
      } else {
        if (!sdkPlayer) _clearOauthCookie(request.response, provider);
        await _jsonNoStore(request, 410, flow);
      }
      return true;
    }
    return false;
  }

  Future<void> _playerRepository(
    HttpRequest request,
    AtprotoAuthProvider? provider,
  ) async {
    applyCorsHeaders(request, originGate);
    final response = request.response;
    if (request.method == 'OPTIONS') {
      response.headers.set(
        'Access-Control-Allow-Methods',
        'GET, POST, OPTIONS',
      );
      response.headers.set(
        'Access-Control-Allow-Headers',
        'authorization, content-type, x-devolve-player-code',
      );
      response.statusCode = 204;
      await response.close();
      return;
    }
    final operation = request.uri.pathSegments.last;
    final method = request.method;
    const reads = {'com.atproto.repo.getRecord'};
    const writes = {
      'com.atproto.repo.putRecord',
      'com.atproto.repo.deleteRecord',
      'com.atproto.repo.uploadBlob',
    };
    if (request.uri.pathSegments.length != 4 ||
        !(method == 'GET' && reads.contains(operation) ||
            method == 'POST' && writes.contains(operation))) {
      await _plainError(
        request,
        404,
        'not_found',
        'unknown repository operation',
      );
      return;
    }
    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!readThrottle.allow(ip)) {
      await _plainError(request, 429, 'quota_exceeded', 'too many requests');
      return;
    }
    final auth = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
    final token = auth.startsWith('Bearer ') ? auth.substring(7).trim() : '';
    final repo = token.isEmpty || store.playerSessionRevoked(token)
        ? null
        : provider?.playerRepository(token);
    if (repo == null) {
      await _plainError(
        request,
        401,
        'unauthorized',
        'Sign in again to access your repository.',
      );
      return;
    }
    if (_playerRepoRequests >= 8) {
      await _plainError(
        request,
        503,
        'quota_exceeded',
        'Repository service is busy.',
      );
      return;
    }
    _playerRepoRequests++;
    try {
      final query = request.uri.queryParameters;
      Uint8List? body;
      String? contentType;
      if (method == 'GET' && query['repo'] != repo.did) {
        await _plainError(
          request,
          403,
          'forbidden',
          'Repository does not belong to the player.',
        );
        return;
      }
      if (method == 'POST') {
        final blob = operation == 'com.atproto.repo.uploadBlob';
        final limit = blob ? 50 * 1024 * 1024 : 2 * 1024 * 1024;
        final buffer = BytesBuilder(copy: false);
        await for (final chunk in request.timeout(
          const Duration(seconds: 30),
        )) {
          if (buffer.length + chunk.length > limit) {
            await _plainError(
              request,
              413,
              'payload_too_large',
              'Repository request is too large.',
            );
            return;
          }
          buffer.add(chunk);
        }
        body = buffer.takeBytes();
        contentType = blob
            ? request.headers.contentType?.toString()
            : 'application/json';
        if (!blob) {
          final record = jsonDecode(utf8.decode(body));
          if (record is! Map || record['repo'] != repo.did) {
            await _plainError(
              request,
              403,
              'forbidden',
              'Repository does not belong to the player.',
            );
            return;
          }
          if (!repo.canWriteCollection(record['collection'])) {
            await _plainError(
              request, 403, 'forbidden_collection',
              'The game lacks permission to write this collection.',
            );
            return;
          }
          body = utf8.encode(jsonEncode(record));
        }
      }
      final upstream = await repo.send(
        method,
        operation,
        query: query,
        body: body,
        contentType: contentType,
      );
      if (upstream.isRedirect) {
        await upstream.stream.listen(null).cancel();
        await _plainError(
          request,
          502,
          'pds_error',
          'Unexpected PDS redirect.',
        );
        return;
      }
      response.headers.contentType = ContentType.json;
      response.headers.set('Cache-Control', 'no-store');
      response.headers.set('X-Content-Type-Options', 'nosniff');
      response.statusCode = upstream.statusCode;
      await response.addStream(
        upstream.stream.timeout(const Duration(seconds: 30)),
      );
      await response.close();
    } on FormatException {
      await _plainError(
        request,
        400,
        'invalid_request',
        'Invalid repository request.',
      );
    } on Exception {
      await _plainError(
        request,
        502,
        'pds_error',
        'Could not access the player repository.',
      );
    } finally {
      _playerRepoRequests--;
    }
  }

  Future<void> _authStart(
    HttpRequest request,
    AtprotoAuthProvider provider,
  ) async {
    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!authThrottle.allow(ip) || !throttle.allow(ip)) {
      await _plainError(request, 429, 'quota_exceeded', 'too many attempts');
      return;
    }
    final params = request.uri.queryParameters;
    final handle = (params['handle'] ?? '').trim();
    if (handle.isEmpty || handle.length > 253) {
      await _plainError(request, 400, 'invalid_request', 'handle is required');
      return;
    }
    String? validatedPopupOrigin;
    final rawOrigin = params['origin']?.trim();
    if (rawOrigin != null && rawOrigin.isNotEmpty) {
      final parsedOrigin = _parseOrigin(rawOrigin);
      if (parsedOrigin == null) {
        await _plainError(request, 400, 'invalid_request', 'invalid origin');
        return;
      }
      if (!originGate.allowed(parsedOrigin)) {
        await _plainError(
          request,
          403,
          'forbidden_origin',
          'origin not allowed',
        );
        return;
      }
      validatedPopupOrigin = parsedOrigin;
    }
    final handoff = params['handoff'];
    final publisher = request.uri.path == '/auth/publisher/start';
    if (publisher && (handoff == null || params.containsKey('return') || params.containsKey('port'))) {
      await _plainError(request,400,'invalid_request','Publisher handoff required.');
      return;
    }
    final playerOnly = request.uri.path == '/auth/player/start';
    final returnTo = params['return'];
    final sdkPlayer = playerOnly && returnTo != null;
    Uri? playerReturn;
    if (sdkPlayer) {
      final uri = Uri.tryParse(returnTo);
      final loopback =
          uri != null &&
          uri.isScheme('http') &&
          uri.host == '127.0.0.1' &&
          uri.hasPort &&
          uri.path == OAuthLoopback.path &&
          !uri.hasQuery;
      if (provider.mintSession == null ||
          uri == null ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasFragment ||
          returnTo.length > 2048 ||
          validatedPopupOrigin != null ||
          handoff == null ||
          !(loopback ||
              (uri.isScheme('https') ||
                      (uri.isScheme('http') &&
                          const {
                            'localhost',
                            '127.0.0.1',
                            '::1',
                          }.contains(uri.host))) &&
                  originGate.allowed(uri.origin))) {
        await _plainError(
          request,
          400,
          'invalid_request',
          'Invalid player callback.',
        );
        return;
      }
      playerReturn = uri;
    }
    final secret = request.uri.path == '/auth/publisher-secret/start';
    if (secret && publisherSecret == null) {
      await _plainError(
        request,
        503,
        'unavailable',
        'Publisher secret management is unconfigured.',
      );
      return;
    }
    final operator = secret || request.uri.path == '/auth/operator/start';
    final port = int.tryParse(params['port'] ?? '');
    final operatorReturn = !secret && operator && returnTo != null
        ? operatorWebOrigin?.resolve(OAuthLoopback.path)
        : null;
    final validOperatorCallback = returnTo == null
        ? port != null && port >= 1 && port <= 65535
        : operatorReturn != null &&
              returnTo == operatorReturn.toString() &&
              !params.containsKey('port');
    if (operator && (handoff == null || !validOperatorCallback)) {
      await _plainError(
        request,
        400,
        'invalid_request',
        'Invalid operator callback.',
      );
      return;
    }
    if (handoff != null &&
        ((!operator && !publisher && !sdkPlayer && request.uri.path != '/auth/start') ||
            validatedPopupOrigin != null ||
            params['format'] != 'json' ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(handoff))) {
      await _plainError(
        request,
        400,
        'invalid_request',
        'Invalid CLI handoff.',
      );
      return;
    }
    PlayerOAuthClient? playerClient;
    final game = params['game'];
    if (sdkPlayer && game != null) {
      final games = playerOAuthGames;
      if (games == null) {
        await _plainError(request, 503, 'unavailable',
            'Game OAuth metadata is unavailable.');
        return;
      }
      try {
        playerClient = await games.resolve(game);
      } on FormatException {
        await _plainError(request, 400, 'invalid_game',
            'Could not verify the published game release.');
        return;
      } on Exception {
        await _plainError(request, 502, 'game_unavailable',
            'Could not read the published game release.');
        return;
      }
    }
    try {
      final flow = await provider.start(
        handle: handle,
        playerOnly: playerOnly,
        operatorPort: operator ? port : null,
        operatorReturn: operatorReturn,
        publisherSecret: secret,
        publisher: publisher,
        handoffChallenge: handoff,
        playerReturn: playerReturn,
        playerClient: playerClient,
        popupOrigin: validatedPopupOrigin,
        clientIp: rateLimitBucketForIp(ip),
      );
      if (playerOnly || params['format'] == 'json') {
        final continueUrl = Uri.parse(
          provider.publicBaseUrl,
        ).replace(path: '/auth/continue', queryParameters: {'flow': flow.id});
        await _jsonNoStore(request, 200, {
          'authorizationUrl': continueUrl.toString(),
          'flow': flow.id,
          'expiresInMs': flow.expiresAt
              .difference(DateTime.now().toUtc())
              .inMilliseconds,
        });
      } else {
        final secret = flow.takeBrowserSecret();
        if (secret != null) {
          _setOauthCookie(request.response, provider, secret);
        }
        request.response.statusCode = 302;
        request.response.headers.set('Cache-Control', 'no-store');
        request.response.headers.set(
          HttpHeaders.locationHeader,
          flow.authorizationUrl.toString(),
        );
        applyCorsHeaders(request, originGate);
        await request.response.close();
      }
    } on StateError {
      await _plainError(
        request,
        503,
        'quota_exceeded',
        'auth busy; retry shortly',
      );
    } on Exception catch (error) {
      stderr.writeln(
        'devolve-server: /auth/start failed for "$handle": $error',
      );
      await _plainError(
        request,
        400,
        'invalid_request',
        'could not start sign-in for that handle',
      );
    }
  }

  Future<void> _authContinue(
    HttpRequest request,
    AtprotoAuthProvider provider,
  ) async {
    final flowId = (request.uri.queryParameters['flow'] ?? '').trim();
    final flow = provider.flowFor(flowId);
    final authUrl = flow?.authorizationUrl;
    if (flow == null || flow.done || authUrl == null) {
      await _plainError(
        request,
        410,
        'not_found',
        'unknown or expired sign-in flow',
      );
      return;
    }
    final secret = flow.takeBrowserSecret();
    if (secret == null) {
      await _plainError(
        request,
        410,
        'already_started',
        'sign-in flow already started',
      );
      return;
    }
    _setOauthCookie(request.response, provider, secret, flow: flow);
    request.response.statusCode = 302;
    request.response.headers.set('Cache-Control', 'no-store');
    request.response.headers.set(
      HttpHeaders.locationHeader,
      authUrl.toString(),
    );
    await request.response.close();
  }

  Future<void> _authCallback(
    HttpRequest request,
    AtprotoAuthProvider provider,
  ) async {
    final state = request.uri.queryParameters['state'];
    final pendingFlow = state == null ? null : provider.flowForState(state);
    if (pendingFlow != null) {
      final cookie = _readOauthCookie(request, provider, flow: pendingFlow);
      if (!pendingFlow.matchesBrowserSecret(cookie)) {
        request.response.statusCode = 403;
        request.response.headers.contentType = ContentType.html;
        request.response.headers.set('Cache-Control', 'no-store');
        request.response.write(
          '<!doctype html><meta charset="utf-8">'
          '<title>Sign-in blocked</title><p>Browser session mismatch — '
          'start sign-in from this browser.</p>',
        );
        await request.response.close();
        return;
      }
    }
    AtprotoAuthFlow? flow;
    try {
      flow = await provider.complete(request.uri);
    } on Exception catch (error) {
      stderr.writeln('devolve-server: /auth/callback failed: $error');
      flow = null;
    }
    request.response.headers.contentType = ContentType.html;
    request.response.headers.set('Cache-Control', 'no-store');
    if (flow == null) {
      _clearOauthCookie(request.response, provider);
      request.response.statusCode = 400;
      request.response.write(
        '<!doctype html><meta charset="utf-8">'
        '<title>Sign-in</title><p>Unknown or expired sign-in. '
        'Start again from the application.</p>',
      );
      await request.response.close();
      return;
    }
    if (flow.playerReturn case final Uri target) {
      final params = {'devolveOAuth': '${flow.id}.${flow.operatorCode}'};
      final loopback =
          target.isScheme('http') &&
          target.host == '127.0.0.1' &&
          target.path == OAuthLoopback.path &&
          !target.hasQuery;
      final location = loopback
          ? target.replace(queryParameters: params)
          : target.replace(fragment: Uri(queryParameters: params).query);
      _clearOauthCookie(request.response, provider, flow: flow);
      request.response.statusCode = 302;
      request.response.headers.set('Referrer-Policy', 'no-referrer');
      request.response.headers.set(
        HttpHeaders.locationHeader,
        location.toString(),
      );
      await request.response.close();
      return;
    }
    if (flow.operator) {
      // Redemption requires the code delivered through the browser and the
      // verifier held by the CLI or configured operator console.
      final code = flow.operatorCode;
      final target = flow.operatorReturn ??
          Uri(
            scheme: 'http',
            host: '127.0.0.1',
            port: flow.operatorPort,
            path: OAuthLoopback.path,
          );
      final redirect = target.replace(
        queryParameters: {
          'state': flow.id,
          'iss': Uri.parse(provider.publicBaseUrl).origin,
          if (code != null) 'code': code else 'error': 'auth_failed',
        },
      );
      _clearOauthCookie(request.response, provider, flow: flow);
      request.response.statusCode = 302;
      request.response.headers.set('Referrer-Policy', 'no-referrer');
      request.response.headers.set(
        HttpHeaders.locationHeader,
        redirect.toString(),
      );
      await request.response.close();
      return;
    }
    if (flow.result != null) {
      final popupOrigin = flow.popupOrigin;
      if (popupOrigin != null) {
        final payload = <String, dynamic>{
          'type': 'devolve:oauth',
          ...flow.result!,
        };
        provider.consumeFlow(flow);
        _clearOauthCookie(request.response, provider);
        final nonce = _cspNonce();
        request.response.headers.set(
          'Content-Security-Policy',
          "default-src 'none'; script-src 'nonce-$nonce'",
        );
        final safePayload = _safeInlineJson(payload);
        final safeOrigin = _safeInlineJson(popupOrigin);
        request.response.statusCode = 200;
        request.response.write(
          '<!doctype html><meta charset="utf-8"><title>Signed in</title>'
          '<p>Signed in. You may close this window.</p>'
          '<script nonce="$nonce">'
          'if (window.opener) {'
          '  window.opener.postMessage($safePayload, $safeOrigin);'
          '}'
          'window.close();'
          '</script>',
        );
        await request.response.close();
        return;
      }
      if (flow.handoffChallenge != null) {
        _clearOauthCookie(request.response, provider);
      }
      final did = _htmlEscape(flow.result!['did'] as String? ?? '');
      request.response.statusCode = 200;
      request.response.write(
        '<!doctype html><meta charset="utf-8">'
        '<title>Signed in</title><p>Signed in as <code>$did</code>. '
        'Return to the application to continue.</p>',
      );
      await request.response.close();
      return;
    }
    _clearOauthCookie(request.response, provider);
    stderr.writeln(
      'devolve-server: /auth/callback: sign-in failed '
      '(flow ${flow.id}): ${flow.error?['message']}',
    );
    request.response.statusCode = 400;
    request.response.write(
      '<!doctype html><meta charset="utf-8">'
      '<title>Sign-in failed</title><p>Sign-in failed. '
      'Return to the application and try again.</p>',
    );
    await request.response.close();
  }

  static bool _isLoopbackHttp(AtprotoAuthProvider provider) {
    if (!provider.allowPrivateNetwork) return false;
    final uri = Uri.tryParse(provider.publicBaseUrl);
    if (uri == null || uri.scheme != 'http') return false;
    return uri.host == '127.0.0.1' ||
        uri.host == 'localhost' ||
        uri.host == '::1';
  }

  static String _oauthCookieName(
    AtprotoAuthProvider provider,
    AtprotoAuthFlow? flow,
  ) {
    final base = _isLoopbackHttp(provider)
        ? 'devolve_oauth'
        : '__Host-devolve_oauth';
    return flow?.playerReturn != null || flow?.operatorReturn != null
        ? '${base}_${flow!.id}'
        : base;
  }

  static void _setOauthCookie(
    HttpResponse response,
    AtprotoAuthProvider provider,
    String secret, {
    AtprotoAuthFlow? flow,
  }) {
    final name = _oauthCookieName(provider, flow);
    final secure = _isLoopbackHttp(provider) ? '' : '; Secure';
    response.headers.add(
      HttpHeaders.setCookieHeader,
      '$name=$secret$secure; HttpOnly; SameSite=Lax; Path=/; Max-Age=300',
    );
  }

  static void _clearOauthCookie(
    HttpResponse response,
    AtprotoAuthProvider provider, {
    AtprotoAuthFlow? flow,
  }) {
    final name = _oauthCookieName(provider, flow);
    final secure = _isLoopbackHttp(provider) ? '' : '; Secure';
    response.headers.add(
      HttpHeaders.setCookieHeader,
      '$name=$secure; HttpOnly; SameSite=Lax; Path=/; Max-Age=0',
    );
  }

  static String? _readOauthCookie(
    HttpRequest request,
    AtprotoAuthProvider provider, {
    AtprotoAuthFlow? flow,
  }) {
    final name = _oauthCookieName(provider, flow);
    for (final cookie in request.cookies) {
      if (cookie.name == name) return cookie.value;
    }
    return null;
  }

  static String? _parseOrigin(String raw) {
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return null;
    }
    final defaultPort = uri.scheme == 'https' ? 443 : 80;
    final port = uri.hasPort && uri.port != defaultPort ? ':${uri.port}' : '';
    return '${uri.scheme.toLowerCase()}://${uri.host.toLowerCase()}$port';
  }

  static String _cspNonce() {
    final rng = Random.secure();
    return base64Url
        .encode(List.generate(16, (_) => rng.nextInt(256)))
        .replaceAll('=', '');
  }

  static String _safeInlineJson(Object? value) => jsonEncode(value)
      .replaceAll('&', r'\u0026')
      .replaceAll('<', r'\u003c')
      .replaceAll('>', r'\u003e')
      .replaceAll('\u2028', r'\u2028')
      .replaceAll('\u2029', r'\u2029');

  Future<void> _operatorHttp(HttpRequest request, String token) async {
    if (request.method != 'POST') {
      return _plainError(request, 405, 'method_not_allowed', 'Use POST.');
    }
    if (operatorHttp == null) {
      return _plainError(
        request,
        503,
        'unavailable',
        'Worker HTTP controls are unconfigured.',
      );
    }
    try {
      final body = await _readBoundedJson(request, 4096);
      if (body == null) throw const FormatException();
      workerHttpTarget(body);
      final actor = operatorSessions.actor(token);
      if (actor == null) {
        await _plainError(
          request,
          401,
          'unauthorized',
          'operator login required',
        );
        return;
      }
      final result = await operatorHttp!({...body, 'actor': actor});
      await _jsonNoStore(request, 200, result);
    } on FormatException {
      await _plainError(
        request,
        400,
        'invalid_request',
        'Invalid worker HTTP command.',
      );
    } on PublishingException catch (e) {
      if (e.status == 409) {
        await _plainError(
          request,
          409,
          'stale_revision',
          'Revision changed. Check http status before resuming.',
        );
      } else {
        await _plainError(
          request,
          503,
          'unavailable',
          'Worker HTTP state is unknown. Check http status.',
        );
      }
    } catch (_) {
      await _plainError(
        request,
        503,
        'unavailable',
        'Worker HTTP state is unknown. Check http status.',
      );
    }
  }

  /// `GET /operator/analytics?metric=&from=&to=`: one daily series over the
  /// catalog. [to] is exclusive. Days without an observation come back as
  /// `coverage: "unavailable"` with a null value, never as zero.
  Future<void> _operatorAnalytics(HttpRequest request) async {
    final rollup = analytics;
    if (rollup == null) {
      await _plainError(
        request,
        503,
        'unavailable',
        'Analytics is not configured on this node.',
      );
      return;
    }
    final query = parseAnalyticsQuery(request.uri.queryParameters);
    if (query.error != null) {
      await _plainError(request, 400, 'invalid_request', query.error!);
      return;
    }
    final metric = query.metric!;
    final series = rollup.series(
      metric,
      query.from!,
      query.to!,
      game: query.game,
    );
    await _jsonNoStore(request, 200, analyticsSeriesJson(series));
  }

  /// `POST /v1/play-events`: the game shell's report, proxied same-origin
  /// by the gateway. Rate-limited per IP; the body is never logged; every
  /// non-throttled request gets a 204 whatever it held, so a collector
  /// problem never reaches the player as an error or a retry.
  Future<void> _playEvents(HttpRequest request) async {
    final ingest = playIngest;
    if (ingest == null) {
      await _plainError(request, 503, 'unavailable', 'Analytics is off.');
      return;
    }
    if (request.method == 'OPTIONS') {
      applyCorsHeaders(request, originGate);
      request.response.headers.set(
        HttpHeaders.accessControlAllowMethodsHeader,
        'POST',
      );
      request.response.headers.set(
        HttpHeaders.accessControlAllowHeadersHeader,
        'content-type',
      );
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }
    if (request.method != 'POST') {
      await _plainError(request, 405, 'method_not_allowed', 'use POST');
      return;
    }
    final ip = _playEventThrottleKey(request);
    if (!playEventThrottle.allow(ip)) {
      // Throttling is a 204 too: a 429 invites retry storms from every
      // open tab at once, and dropping the report harms nothing.
      request.response.statusCode = HttpStatus.noContent;
      request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
      await request.response.close();
      return;
    }
    final bytes = <int>[];
    try {
      await for (final chunk in request.timeout(const Duration(seconds: 10))) {
        if (bytes.length + chunk.length > playMaxBodyBytes) break;
        bytes.addAll(chunk);
      }
    } on TimeoutException {
      // Fall through: a short body is rejected by the decoder anyway.
    }
    ingest.accept(utf8.decode(bytes, allowMalformed: true));
    request.response.statusCode = HttpStatus.noContent;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    await request.response.close();
  }

  static final _hexKey = RegExp(r'^[0-9a-f]{16,64}$');

  String _playEventThrottleKey(HttpRequest request) {
    final secret = playEventsProxySecret?.trim();
    if (secret != null && secret.isNotEmpty) {
      final provided = request.headers.value('x-devolve-play-proxy')?.trim();
      final clientKey = request.headers.value('x-devolve-client-key')?.trim();
      if (provided != null &&
          clientKey != null &&
          _hexKey.hasMatch(clientKey) &&
          _constantTimeEquals(provided, secret)) {
        return 'proxy:$clientKey';
      }
    }
    return resolveClientIp(request, trustedProxies: trustedProxies);
  }

  static bool _constantTimeEquals(String a, String b) {
    final ab = utf8.encode(a);
    final bb = utf8.encode(b);
    if (ab.length != bb.length) return false;
    var diff = 0;
    for (var i = 0; i < ab.length; i++) {
      diff |= ab[i] ^ bb[i];
    }
    return diff == 0;
  }

  /// `GET /v1/publisher/analytics?metric=&from=&to=&game=`: one of the
  /// signed-in publisher's own games, browser metrics only, completed UTC
  /// days only, with days under five launches withheld.
  ///
  /// The publisher is whoever the session names — never a request
  /// parameter — and the game URI's publisher DID must match it, so a
  /// publisher cannot read another's series and cannot tell whether
  /// another's game exists.
  Future<void> _publisherAnalytics(HttpRequest request) async {
    if (request.method == 'OPTIONS') {
      applyCorsHeaders(request, originGate);
      request.response.headers.set(
        HttpHeaders.accessControlAllowMethodsHeader,
        'GET, OPTIONS',
      );
      request.response.headers.set(
        HttpHeaders.accessControlAllowHeadersHeader,
        'authorization',
      );
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }
    applyCorsHeaders(request, originGate);
    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!readThrottle.allow(ip)) {
      await _plainError(request, 429, 'quota_exceeded', 'too many requests');
      return;
    }
    final publisherDid = await _resolveAuthenticatedPublisher(request);
    if (publisherDid == null || !validDid(publisherDid)) {
      await _plainError(
        request,
        401,
        'unauthorized',
        'publisher sign-in required',
      );
      return;
    }
    if (store.isDidBlocked(publisherDid)) {
      await _plainError(request, 403, 'forbidden', 'publisher DID is blocked');
      return;
    }
    if (request.method != 'GET') {
      await _plainError(request, 405, 'method_not_allowed', 'use GET');
      return;
    }
    final rollup = analytics;
    if (rollup == null) {
      await _plainError(
        request,
        503,
        'unavailable',
        'Analytics is not configured on this node.',
      );
      return;
    }
    final result = publisherAnalytics(
      rollup: rollup,
      publisherDid: publisherDid,
      params: request.uri.queryParameters,
      today: analyticsDay(rollup.now()),
    );
    final series = result.series;
    if (series == null) {
      await _plainError(
        request,
        result.status,
        result.code ?? 'invalid_request',
        result.message ?? 'invalid request',
      );
      return;
    }
    await _jsonNoStore(request, 200, analyticsSeriesJson(series));
  }

  Future<void> _publisherRealtime(HttpRequest request) async {
    if (request.method == 'OPTIONS') {
      applyCorsHeaders(request, originGate);
      request.response.headers.set(
        HttpHeaders.accessControlAllowMethodsHeader,
        'GET, POST, OPTIONS',
      );
      request.response.headers.set(
        HttpHeaders.accessControlAllowHeadersHeader,
        'authorization, content-type',
      );
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }
    applyCorsHeaders(request, originGate);
    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!authThrottle.allow(ip)) {
      await _plainError(request, 429, 'quota_exceeded', 'too many requests');
      return;
    }
    final publisherDid = await _resolveAuthenticatedPublisher(request);
    if (publisherDid == null || !validDid(publisherDid)) {
      await _plainError(
        request,
        401,
        'unauthorized',
        'publisher sign-in required',
      );
      return;
    }
    if (store.isDidBlocked(publisherDid)) {
      await _plainError(request, 403, 'forbidden', 'publisher DID is blocked');
      return;
    }
    if (request.method == 'GET') {
      final grants = store.listRealtimeGrants(publisherDid: publisherDid);
      await _jsonNoStore(request, 200, {
        'publisherDid': publisherDid,
        'maxFreeGames': PolicyStore.maxFreeGamesPerPublisher,
        'grants': grants,
      });
      return;
    }
    if (request.method != 'POST') {
      await _plainError(request, 405, 'method_not_allowed', 'use GET or POST');
      return;
    }
    final body = await _readBoundedJson(request, 4096);
    if (body == null) {
      await _plainError(request, 400, 'invalid_request', 'invalid JSON body');
      return;
    }
    final gameUri = body['gameUri'];
    final enabled = body['enabled'];
    if (gameUri is! String || enabled is! bool) {
      await _plainError(
        request,
        400,
        'invalid_request',
        'gameUri (string) and enabled (boolean) are required',
      );
      return;
    }
    final parsed = _parseCatalogGameUri(gameUri.trim());
    if (parsed == null) {
      await _plainError(
        request,
        400,
        'invalid_request',
        'invalid game catalog AT URI',
      );
      return;
    }
    if (parsed.publisherDid != publisherDid) {
      await _plainError(
        request,
        403,
        'forbidden',
        'you can only manage realtime for your own games',
      );
      return;
    }
    if (enabled && store.isGameBlocked(gameUri.trim())) {
      await _plainError(request, 403, 'forbidden', 'game is blocked');
      return;
    }
    try {
      final grant = store.setRealtimeGrant(
        gameUri: gameUri.trim(),
        publisherDid: publisherDid,
        enabled: enabled,
      );
      await _jsonNoStore(request, 200, {'grant': grant});
    } on RealtimeGrantLimitException catch (error) {
      await _plainError(
        request,
        429,
        'free_tier_limit_reached',
        error.toString(),
      );
    }
  }

  Future<String?> _resolveAuthenticatedPublisher(HttpRequest request) async {
    if (authenticatePublisher != null) {
      return await authenticatePublisher!(request);
    }
    final did = store.publisherFor(request.headers.value(HttpHeaders.authorizationHeader),
        request.uri.path.endsWith('/analytics') ? 'analytics' : 'realtime');
    if (did != null && did.startsWith('did:web:') && !store.isDidWebApproved(did)) return null;
    return did;
  }

  Future<void> _operatorRealtime(HttpRequest request,String actor) async {
    if (request.method == 'GET') {
      final publisherDid = request.uri.queryParameters['publisherDid']?.trim();
      final grants = store.listRealtimeGrants(
        publisherDid: publisherDid != null && publisherDid.isNotEmpty
            ? publisherDid
            : null,
      );
      await _jsonNoStore(request, 200, {'grants': grants});
      return;
    }
    if (request.method != 'POST') {
      await _plainError(request, 405, 'method_not_allowed', 'use GET or POST');
      return;
    }
    final body = await _readBoundedJson(request, 4096);
    if (body == null) {
      await _plainError(request, 400, 'invalid_request', 'invalid JSON body');
      return;
    }
    final gameUri = body['gameUri'];
    final enabled = body['enabled'];
    if (gameUri is! String || enabled is! bool) {
      await _plainError(
        request,
        400,
        'invalid_request',
        'gameUri (string) and enabled (boolean) are required',
      );
      return;
    }
    final parsed = _parseCatalogGameUri(gameUri.trim());
    if (parsed == null) {
      await _plainError(
        request,
        400,
        'invalid_request',
        'invalid game catalog AT URI',
      );
      return;
    }
    try {
      final grant = store.operatorChange(actor,'realtime.set',gameUri.trim(),()=>store.setRealtimeGrant(
        gameUri: gameUri.trim(),
        publisherDid: parsed.publisherDid,
        enabled: enabled,
        inTransaction:true,
      ));
      await _jsonNoStore(request, 200, {'grant': grant});
    } on RealtimeGrantLimitException catch (error) {
      await _plainError(
        request,
        429,
        'free_tier_limit_reached',
        error.toString(),
      );
    }
  }

  static ({String publisherDid, String rkey})? _parseCatalogGameUri(
    String raw,
  ) {
    if (!raw.startsWith('at://')) return null;
    final parts = raw.substring(5).split('/');
    if (parts.length != 3 ||
        !validDid(parts[0]) ||
        parts[1] != catalogCollection ||
        !isGameKey(parts[2])) {
      return null;
    }
    return (publisherDid: parts[0], rkey: parts[2]);
  }

  Future<void> _operatorModeration(HttpRequest request,String actor) async {
    if (request.method == 'GET') {
      final kind = request.uri.queryParameters['kind']?.trim();
      if (kind != null &&
          kind.isNotEmpty &&
          kind != 'did' &&
          kind != 'game' &&
          kind != 'allow_did_web') {
        await _plainError(
          request,
          400,
          'invalid_request',
          'kind must be did, game, or allow_did_web',
        );
        return;
      }
      final blocks = switch (kind) {
        'allow_did_web' => store.listApprovedDidWeb(),
        'did' || 'game' => store.listModerationBlocks(kind: kind),
        _ => [...store.listModerationBlocks(), ...store.listApprovedDidWeb()],
      };
      await _jsonNoStore(request, 200, {'blocks': blocks});
      return;
    }
    if (request.method == 'POST') {
      final raw = await _readBoundedJson(request, 16384);
      if (raw == null) {
        await _plainError(request, 400, 'invalid_request', 'invalid JSON body');
        return;
      }
      final kind = raw['kind'];
      final target = raw['target'];
      final note = raw['note'] is String ? raw['note'] as String : '';
      if ((kind != 'did' && kind != 'game' && kind != 'allow_did_web') ||
          target is! String ||
          target.trim().isEmpty ||
          target.length > 512) {
        await _plainError(
          request,
          400,
          'invalid_request',
          'kind (did|game|allow_did_web) and target are required',
        );
        return;
      }
      final cleanTarget = target.trim();
      if (kind == 'allow_did_web') {
        if (!cleanTarget.startsWith('did:web:')) {
          await _plainError(
            request,
            400,
            'invalid_request',
            'allow_did_web target must start with did:web:',
          );
          return;
        }
        store.operatorChange(actor,'allow_did_web.add',cleanTarget,()=>store.approveDidWeb(cleanTarget, note: note));
      } else {
        store.operatorChange(actor,'$kind.block',cleanTarget,()=>store.setModerationBlock(
          kind: kind as String,
          target: cleanTarget,
          note: note,
        ));
        if (kind == 'did') {
          hub?.directory.purgeBlockedDid(cleanTarget);
        } else {
          hub?.directory.purgeBlockedGame(cleanTarget);
        }
      }
      await _jsonNoStore(request, 200, {
        'ok': true,
        'kind': kind,
        'target': cleanTarget,
      });
      return;
    }
    if (request.method == 'DELETE') {
      final kind = request.uri.queryParameters['kind']?.trim() ?? '';
      final target = request.uri.queryParameters['target']?.trim() ?? '';
      if ((kind != 'did' && kind != 'game' && kind != 'allow_did_web') ||
          (target.isEmpty || target.length > 512)) {
        await _plainError(
          request,
          400,
          'invalid_request',
          'kind (did|game|allow_did_web) and target query parameters are required',
        );
        return;
      }
      if (kind == 'allow_did_web') {
        store.operatorChange(actor,'allow_did_web.remove',target,()=>store.revokeDidWeb(target));
      } else {
        store.operatorChange(actor,'$kind.restore',target,()=>store.removeModerationBlock(kind: kind, target: target));
      }
      await _jsonNoStore(request, 200, {
        'ok': true,
        'kind': kind,
        'target': target,
      });
      return;
    }
    await _plainError(request, 405, 'method_not_allowed', 'unsupported method');
  }

  Future<void> _operatorCuration(HttpRequest request,String actor) async {
    if (request.method == 'GET') {
      await _jsonNoStore(request, 200, {'curation': store.listFeedCuration()});
      return;
    }
    if (request.method == 'POST') {
      final raw = await _readBoundedJson(request, 16384);
      if (raw == null) {
        await _plainError(request, 400, 'invalid_request', 'invalid JSON body');
        return;
      }
      final gameUri = raw['gameUri'];
      if (gameUri is! String ||
          !gameUri.trim().startsWith('at://') ||
          gameUri.length > 512) {
        await _plainError(
          request,
          400,
          'invalid_request',
          'gameUri (at://...) is required',
        );
        return;
      }
      final rawBoost = raw['boost'] ?? 0;
      if (rawBoost is! int || rawBoost < -10000 || rawBoost > 10000) {
        await _plainError(
          request,
          400,
          'invalid_request',
          'boost must be an integer between -10000 and 10000',
        );
        return;
      }
      final hidden = raw['hidden'] == true;
      final note = raw['note'] is String ? raw['note'] as String : '';
      final cleanUri = gameUri.trim();
      store.operatorChange(actor,'curation.set',cleanUri,(){
      if (rawBoost == 0 && !hidden) {
        store.removeFeedCuration(cleanUri);
      } else {
        store.setFeedCuration(
          gameUri: cleanUri,
          boost: rawBoost,
          hidden: hidden,
          note: note,
        );
      }
      });
      await _jsonNoStore(request, 200, {
        'ok': true,
        'gameUri': cleanUri,
        'boost': rawBoost,
        'hidden': hidden,
      });
      return;
    }
    if (request.method == 'DELETE') {
      final gameUri = request.uri.queryParameters['gameUri']?.trim() ?? '';
      if (gameUri.isEmpty) {
        await _plainError(
          request,
          400,
          'invalid_request',
          'gameUri query parameter is required',
        );
        return;
      }
      store.operatorChange(actor,'curation.remove',gameUri,()=>store.removeFeedCuration(gameUri));
      await _jsonNoStore(request, 200, {'ok': true, 'gameUri': gameUri});
      return;
    }
    await _plainError(request, 405, 'method_not_allowed', 'unsupported method');
  }

  static Future<Map<String, dynamic>?> _readBoundedJson(
    HttpRequest request,
    int maxBytes,
  ) async {
    final bytes = <int>[];
    await for (final chunk in request) {
      if (bytes.length + chunk.length > maxBytes) return null;
      bytes.addAll(chunk);
    }
    try {
      final decoded = jsonDecode(utf8.decode(bytes));
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  static String _htmlEscape(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  Future<bool> _plainErrorBool(
    HttpRequest request,
    int status,
    String code,
    String message,
  ) async {
    await _plainError(request, status, code, message);
    return true;
  }

  Future<void> _jsonNoStore(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) async {
    if (_closed) return;
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set('Cache-Control', 'no-store');
    applyCorsHeaders(request, originGate);
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  Future<void> _plainError(
    HttpRequest request,
    int status,
    String code,
    String message,
  ) async {
    if (_closed) return;
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    applyCorsHeaders(request, originGate);
    request.response.write(
      jsonEncode({
        'error': {'code': code, 'message': message},
      }),
    );
    await request.response.close();
  }
}
