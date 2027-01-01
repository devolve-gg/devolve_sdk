import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:devolve_realtime/devolve_realtime.dart'
    show AgentRelay, PlayTicketSigner, RealtimeServer, RuntimeSampler;
import 'package:physics_react3d/physics_react3d.dart'
    show PhysicsBackend, React3dPhysicsBackend;

import 'src/authority.dart';
import 'src/common.dart';
import 'src/moderation_sync.dart';
import 'src/wasm_host.dart';
import 'src/wasm_module_loader.dart';
import 'src/wasm_world_authority.dart';
import 'src/world_router.dart';

export 'package:devolve_realtime/devolve_realtime.dart'
    show AgentRelay, RealtimeServer, RelayWorldModule;
export 'src/authority.dart' show Authorities, Repository, RpcError;
export 'src/moderation_sync.dart' show ModerationSync;
export 'src/wasm_host.dart' show WasmFailure, WasmHost, WasmHostPool;
export 'src/wasm_module_loader.dart'
    show
        PdsWasmModuleLoader,
        ResolvedGameRelease,
        ResolvedPhysicsCapability,
        ResolvedRoomWorkerCapability;
export 'src/wasm_world_authority.dart';
export 'src/world_router.dart' show WorldModuleRouter;

class MultiplayerRuntime {
  MultiplayerRuntime(
    Map<String, String> env, {
    HttpClient? client,
    WasmModuleLoader? wasmModuleLoader,
    Future<ResolvedGameRelease> Function(String gameUri)? resolveRelease,
    PhysicsBackend Function()? physicsBackendFactory,
    WasmWorldPersistence? persistence,
    FutureOr<String?> Function(HttpRequest request)? authenticatePlayer,
    Duration moderationPollInterval = const Duration(seconds: 5),
  }) : _env = Map<String, String>.unmodifiable(env) {
    final allowPrivateNetwork = env['WORKER_ALLOW_PRIVATE_NETWORK'] == 'true';
    final isProduction = env['WORKER_PRODUCTION'] == 'true';
    final allowInlineModules = env['WORKER_ALLOW_INLINE_WASM'] == 'true';
    if (isProduction && (allowPrivateNetwork || allowInlineModules)) {
      throw const FormatException(
        'Production workers require public PDS resolution and published modules.',
      );
    }
    final binary = (env['WORKER_WASM_HOST'] ?? 'devolve-wasm-host').trim();
    final maxWorlds = _intEnv(env['REALTIME_MAX_SESSIONS'], 256);
    final maxWasmInstances = _intEnv(
      env['WORKER_MAX_WASM_INSTANCES'] ?? env['WORKER_MAX_WASM_WORLDS'],
      maxWorlds,
    ).clamp(1, 1024);
    final maxHttpWorlds = int.tryParse(env['WORKER_MAX_HTTP_WORLDS'] ?? '16');
    if (maxHttpWorlds == null || maxHttpWorlds < 0 || maxHttpWorlds > 1024) {
      throw const FormatException(
        'WORKER_MAX_HTTP_WORLDS must be between 0 and 1024.',
      );
    }

    if ((env['WORKER_AUTHORITY_NODE'] ?? '').trim().isNotEmpty ||
        (env['WORKER_INTERNAL_TOKEN'] ?? '').trim().isNotEmpty) {
      throw const FormatException(
        'The worker no longer accepts WORKER_AUTHORITY_NODE or '
        'WORKER_INTERNAL_TOKEN. Set WORKER_AUTHORITY_URL and '
        'WORKER_AUTHORITY_TOKEN for the standalone authority service, and '
        'WORKER_MODERATION_URL and WORKER_MODERATION_TOKEN for moderation.',
      );
    }
    for (final role in ['AUTHORITY', 'MODERATION']) {
      final url = env['WORKER_${role}_URL'];
      final token = (env['WORKER_${role}_TOKEN'] ?? '').trim();
      if (url == null && token.isEmpty) continue;
      if (url == null) {
        throw FormatException(
          'Set WORKER_${role}_URL for the configured token.',
        );
      }
      final uri = Uri.tryParse(url);
      if (uri == null ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment ||
          !['', '/'].contains(uri.path) ||
          !(uri.scheme == 'https' ||
              (allowPrivateNetwork && uri.scheme == 'http'))) {
        throw FormatException('Invalid WORKER_${role}_URL.');
      }
      if (token.isEmpty) {
        throw FormatException(
          'Set WORKER_${role}_TOKEN for the configured service.',
        );
      }
    }
    authorities = Authorities(
      nodeOrigin: env['WORKER_AUTHORITY_URL'],
      internalToken: env['WORKER_AUTHORITY_TOKEN'],
      allowPrivateNetwork: allowPrivateNetwork,
      client: client,
    );
    final rawProcs = int.tryParse((env['WORKER_WASM_PROCS'] ?? '').trim());
    wasmHostPool = WasmHostPool(
      binary,
      processes: (rawProcs != null && rawProcs > 0) ? rawProcs : null,
      maxInstancesTotal: maxWasmInstances,
      maxHttpWorlds: maxHttpWorlds.clamp(0, maxWasmInstances),
      requireSandbox: isProduction,
    );

    final defaultPds =
        env['WORKER_AUTHORITY_PDS']?.trim() ?? 'https://pds.devolve.gg';
    _moduleLoader = PdsWasmModuleLoader(
      defaultPdsOrigin: defaultPds,
      plcDirectoryUrl: env['WORKER_PLC_DIRECTORY'] ?? 'https://plc.directory',
      allowInlineModules: allowInlineModules,
      isDidBlocked: (did) => moderationSync.isDidBlocked(did),
      allowPrivateNetwork: allowPrivateNetwork,
    );

    final trustedProxies = _csv(env['REALTIME_TRUSTED_PROXIES']).toSet();
    if (trustedProxies.contains('*')) {
      throw const FormatException(
        'REALTIME_TRUSTED_PROXIES cannot contain wildcard "*"; specify explicit IP literals or CIDRs.',
      );
    }
    final allowedOrigins = _csv(env['REALTIME_ALLOWED_ORIGINS']);
    final allowAnyOrigin = env['REALTIME_ALLOW_ANY_ORIGIN'] == 'true';
    if (isProduction && allowedOrigins.isEmpty && !allowAnyOrigin) {
      throw const FormatException(
        'REALTIME_ALLOWED_ORIGINS must be non-empty in production unless REALTIME_ALLOW_ANY_ORIGIN=true.',
      );
    }
    final minSecretLen = isProduction ? 32 : 16;
    final ticketSecret = (env['PLAY_TICKET_SECRET'] ?? '').trim();
    if (ticketSecret.isNotEmpty && ticketSecret.length < minSecretLen) {
      throw FormatException(
        'PLAY_TICKET_SECRET must be at least $minSecretLen characters.',
      );
    }
    if (isProduction) {
      final execToken = (env['WORKER_EXECUTOR_TOKEN'] ?? '').trim();
      if (execToken.isNotEmpty && execToken.length < 32) {
        throw const FormatException(
          'WORKER_EXECUTOR_TOKEN must be at least 32 characters in production.',
        );
      }
      for (final name in [
        'WORKER_AUTHORITY_TOKEN',
        'WORKER_MODERATION_TOKEN',
      ]) {
        final internalToken = (env[name] ?? '').trim();
        if (internalToken.isNotEmpty && internalToken.length < 32) {
          throw FormatException(
            '$name must be at least 32 characters in production.',
          );
        }
      }
    }

    moderationSync = ModerationSync(
      nodeOrigin: env['WORKER_MODERATION_URL'],
      internalToken: env['WORKER_MODERATION_TOKEN'],
      pollInterval: moderationPollInterval,
      onDidBlocked: (did) async {
        await realtime?.destroyWorldsForDid(did);
      },
      onGameBlocked: (gameUri) async {
        await realtime?.destroyWorldsForGame(gameUri);
      },
      onRealtimeRevoked: (gameUri) async {
        await realtime?.destroyWorldsForGame(gameUri);
      },
      client: client,
    );

    final playTicketSigner = ticketSecret.length >= minSecretLen
        ? PlayTicketSigner(ticketSecret)
        : null;
    final rawRequireTicket = env['REALTIME_REQUIRE_PLAY_TICKET']
        ?.trim()
        .toLowerCase();
    requirePlayTicket = rawRequireTicket != 'false';
    if (isProduction &&
        requirePlayTicket &&
        playTicketSigner == null &&
        authenticatePlayer == null) {
      throw const FormatException(
        'PLAY_TICKET_SECRET must be configured in production unless REALTIME_REQUIRE_PLAY_TICKET=false.',
      );
    }
    if (!requirePlayTicket) {
      stderr.writeln(
        'WARNING: REALTIME_REQUIRE_PLAY_TICKET=false allows unauthenticated WebSocket world joins without a play ticket.',
      );
    }
    final rawRequireGrant = env['REALTIME_REQUIRE_GRANT']?.trim().toLowerCase();
    final requireRealtimeGrant = rawRequireGrant != null
        ? rawRequireGrant == 'true'
        : (isProduction && moderationSync.isConfigured);
    final rawMaxInboundMessages = env['REALTIME_MAX_INBOUND_MSGS_PER_SEC'];
    final maxInboundMsgsPerSec = _intEnv(rawMaxInboundMessages, 30);
    final maxInboundBytesPerSec = _intEnv(
      env['REALTIME_MAX_INBOUND_BYTES_PER_SEC'],
      8 * 1024,
    );
    final maxOutboundFanoutPerSec = _intEnv(
      env['REALTIME_MAX_OUTBOUND_FANOUT_BYTES_PER_SEC'],
      512 * 1024,
    );
    final rawDailyEgress = env['REALTIME_MAX_DAILY_GAME_EGRESS_BYTES']?.trim();
    final maxDailyGameEgressBytes = rawDailyEgress == '0'
        ? null
        : _intEnv(rawDailyEgress, 1024 * 1024 * 1024);

    final wasmFactory = WasmAuthorityFactory(
      pool: wasmHostPool,
      loadModule: wasmModuleLoader ?? _moduleLoader.load,
      loadVerified: wasmModuleLoader == null
          ? _moduleLoader.loadVerified
          : null,
      requestHttp: authorities.workerHttp,
      persistence: persistence ?? AuthorityWorldPersistence(authorities),
      maxInboundMessagesPerSecond: maxInboundMsgsPerSec,
      maxInboundBytesPerSecond: maxInboundBytesPerSec,
      maxOutboundFanoutBytesPerSecond: maxOutboundFanoutPerSec,
    );
    final router = WorldModuleRouter(
      physicsMaxInboundMessagesPerSecond: _intEnv(
        env['REALTIME_PHYSICS_MAX_INBOUND_MSGS_PER_SEC'],
        _intEnv(rawMaxInboundMessages, 120),
      ),
      wasmFactory: wasmFactory,
      resolveRelease: resolveRelease ?? _moduleLoader.resolveGameRelease,
      loadPhysicsScene: _moduleLoader.loadPhysicsScene,
      physicsBackendFactory: physicsBackendFactory ?? React3dPhysicsBackend.new,
      forceWasm: wasmModuleLoader != null,
      allowInlineModules: allowInlineModules,
      maxInboundMessagesPerSecond: maxInboundMsgsPerSec,
      maxInboundBytesPerSecond: maxInboundBytesPerSec,
      maxOutboundFanoutBytesPerSecond: maxOutboundFanoutPerSec,
    );
    realtime = RealtimeServer(
      allowedOrigins: allowedOrigins,
      trustedProxies: trustedProxies,
      isDidBlocked: moderationSync.isDidBlocked,
      isGameBlocked: moderationSync.isGameBlocked,
      isDidWebApproved: moderationSync.isDidWebApproved,
      isRealtimeEnabled: moderationSync.isRealtimeEnabled,
      requireRealtimeGrant: requireRealtimeGrant,
      resolveAutoService: router.autoService,
      maxWorlds: maxWorlds,
      maxReservedCapacity: _intEnv(env['REALTIME_MAX_CAPACITY'], 4096),
      maxWorldCapacity: _intEnv(
        env['REALTIME_MAX_WORLD_CAPACITY'],
        requireRealtimeGrant ? 16 : 64,
      ),
      maxWorldsPerDid: _intEnv(env['REALTIME_MAX_SESSIONS_PER_DID'], 3),
      maxWorldsPerGame: _intEnv(env['REALTIME_MAX_SESSIONS_PER_GAME'], 4),
      maxDailyGameEgressBytes: maxDailyGameEgressBytes,
      worldBuilder: router.build,
      authenticatePlayer: authenticatePlayer,
      playTicketSigner: playTicketSigner,
      requirePlayTicket: requirePlayTicket,
      defaultPdsOrigin: defaultPds,
      plcDirectoryUrl: env['WORKER_PLC_DIRECTORY'] ?? 'https://plc.directory',
      allowPrivateNetwork: allowPrivateNetwork,
    );
    wasmFactory.onFatalError = (key) =>
        unawaited(realtime?.supervisor.destroy(key));
    agentRelay = AgentRelay(
      allowedOrigins: allowedOrigins,
      trustedProxies: trustedProxies,
      maxPairings: _intEnv(env['AGENT_RELAY_MAX_PAIRINGS'], 256),
      maxPairingsPerIp: _intEnv(env['AGENT_RELAY_MAX_PAIRINGS_PER_IP'], 4),
      maxRequestBytes: _intEnv(
        env['AGENT_RELAY_MAX_REQUEST_BYTES'],
        4 * 1024 * 1024,
      ),
    );
  }

  final Map<String, String> _env;
  late final Authorities authorities;
  late final ModerationSync moderationSync;
  late final WasmHostPool wasmHostPool;
  late final PdsWasmModuleLoader _moduleLoader;
  late final bool requirePlayTicket;
  RealtimeServer? realtime;
  AgentRelay? agentRelay;
  final _pending = <Future<void>>{};
  HttpServer? _executorServer, _worldServer;
  var _stopping = false;

  Future<({int executor, int worlds})> start(
    InternetAddress address,
    int executorPort,
    int worldPort, {
    InternetAddress? executorAddress,
  }) async {
    if (_env['WORKER_PRODUCTION'] == 'true') {
      await wasmHostPool.start();
    }
    if (realtime case final server?) {
      moderationSync.reportRuntime(
        RuntimeSampler(supervisor: server.supervisor),
      );
    }
    if (moderationSync.isConfigured) {
      await moderationSync.syncNow();
      if (moderationSync.revision == null) {
        throw StateError('Could not load the initial moderation snapshot.');
      }
    }
    final executor = await HttpServer.bind(
      executorAddress ?? address,
      executorPort,
    );
    _executorServer = executor;
    try {
      _worldServer = await HttpServer.bind(address, worldPort);
    } catch (_) {
      await executor.close();
      rethrow;
    }
    moderationSync.start();
    executor.listen((request) => _serve(request, _admin));
    _worldServer!.listen((request) => _serve(request, _edge));
    return (executor: executor.port, worlds: _worldServer!.port);
  }

  void _serve(HttpRequest request, Future<void> Function(HttpRequest) handler) {
    final future = handler(request);
    _pending.add(future);
    unawaited(
      future.whenComplete(() => _pending.remove(future)).catchError((
        Object error,
        StackTrace stack,
      ) {
        stderr.writeln('Worker HTTP response failed');
      }),
    );
  }

  int _activeBuildChecks = 0;

  Future<void> _buildReadiness(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Cache-Control', 'no-store');
    if (_activeBuildChecks >= 4) {
      await _json(response, 503, {'error': 'Build validation is busy.'});
      return;
    }
    _activeBuildChecks++;
    try {
      final query = request.uri.queryParameters;
      await _moduleLoader.validateRelease(
        query['did'] ?? '',
        query['key'] ?? '',
        query['cid'] ?? '',
        wasmHostPool.validate,
      );
      await _json(response, 200, {'ok': true});
    } on FormatException {
      await _json(response, 404, {'error': 'Build or worker unavailable.'});
    } on WasmFailure {
      await _json(response, 422, {
        'error': 'The Wasm worker could not compile.',
      });
    } on Exception {
      await _json(response, 503, {'error': 'Could not validate the build.'});
    } finally {
      _activeBuildChecks--;
    }
  }

  Future<void> _admin(HttpRequest request) async {
    final path = request.uri.path;
    if (request.method == 'GET' && path == '/health') {
      await _json(request.response, 200, {
        'status': 'ok',
        'requirePlayTicket': requirePlayTicket,
      });
      return;
    }
    if (request.method == 'GET' && path == '/v1/build-readiness') {
      await _buildReadiness(request);
      return;
    }
    var status = 200;
    Json response;
    try {
      _checkAuth(request);
      if (request.method != 'POST' || path != '/validate') {
        throw const Refused(404, 'Unknown operation.');
      }
      final body = await _body(request, 710000);
      final profile = body['profile'] == 'deterministic'
          ? 'deterministic'
          : 'standard';
      try {
        await wasmHostPool.validate(decodeModule(body['module']), profile);
      } on WasmFailure {
        throw const Refused(422, 'The Wasm worker could not compile.');
      }
      response = {'ok': true, 'profile': profile};
    } on Refused catch (error) {
      (status, response) = (error.status, {'error': error.message});
    } on FormatException {
      (status, response) = (400, {'error': 'Invalid request.'});
    } catch (_) {
      (status, response) = (503, {'error': 'Worker runtime unavailable.'});
    }
    await _json(request.response, status, response);
  }

  Future<void> _edge(HttpRequest request) async {
    if (realtime != null && await realtime!.handle(request)) {
      return;
    }
    if (agentRelay != null && await agentRelay!.handle(request)) {
      return;
    }
    if (request.method == 'GET' && request.uri.path == '/health') {
      await _json(request.response, 200, {
        'status': 'ok',
        'requirePlayTicket': requirePlayTicket,
      });
      return;
    }
    if (request.method == 'GET' && request.uri.path == '/v1/build-readiness') {
      await _admin(request);
      return;
    }
    await _json(request.response, 404, {'error': 'Not found.'});
  }

  void _checkAuth(HttpRequest request) {
    if (!authorized(
      _env['WORKER_EXECUTOR_TOKEN'],
      request.headers.value(HttpHeaders.authorizationHeader) ?? '',
    )) {
      throw const Refused(401, 'Unauthorized.');
    }
  }

  Future<void> close() async {
    if (_stopping) return;
    _stopping = true;
    moderationSync.close();
    await Future.wait([
      if (_executorServer case final server?) server.close(force: true),
      if (_worldServer case final server?) server.close(force: true),
    ]);
    await realtime?.close();
    await agentRelay?.close();
    await Future.wait(
      _pending.map(
        (request) => request.catchError((Object _, StackTrace _) {}),
      ),
    );
    await wasmHostPool.close();
    _moduleLoader.close();
    authorities.close();
  }
}

typedef WorkerRuntime = MultiplayerRuntime;

List<String> _csv(String? raw) => (raw ?? '')
    .split(',')
    .map((s) => s.trim())
    .where((s) => s.isNotEmpty)
    .toList();

int _intEnv(String? raw, int fallback) {
  final parsed = int.tryParse((raw ?? '').trim());
  return (parsed != null && parsed > 0) ? parsed : fallback;
}

Future<Json> _body(HttpRequest request, int maximum) async {
  final length = request.contentLength;
  if (length == 0 || length > maximum) {
    throw const Refused(413, 'Invalid request size.');
  }
  final bytes = <int>[];
  try {
    await for (final chunk in request.timeout(const Duration(seconds: 8))) {
      if (bytes.length + chunk.length > maximum) {
        throw const Refused(413, 'Invalid request size.');
      }
      bytes.addAll(chunk);
    }
  } on TimeoutException {
    throw const Refused(408, 'Request timed out.');
  }
  if (bytes.isEmpty) throw const Refused(413, 'Invalid request size.');
  return object(jsonDecode(utf8.decode(bytes)));
}

Future<void> _json(HttpResponse response, int status, Json body) async {
  response.statusCode = status;
  response.headers.contentType = ContentType.json;
  response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
  response.write(jsonEncode(body));
  await response.close();
}
