import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:devolve_worlds/devolve_worlds.dart';

import 'bounded_websocket.dart';
import 'listener_gates.dart';
import 'play_ticket.dart';
import 'safe_http.dart';
import 'server_socket_connection.dart';
import 'world_supervisor.dart';

/// Stateless, RAM-only `/play/<hostDid>/<rkey>` WebSocket handler for running
/// PDS-backed realtime sessions inside `apps/multiplayer_runtime`.
///
/// Resolves `at://<hostDid>/gg.devolve.world/<tid>` from the host's PDS
/// with in-flight fetch coalescing and synchronous slot reservation before
/// `WebSocketTransformer.upgrade`.
class RealtimeServer {
  RealtimeServer({
    List<String> allowedOrigins = const [],
    this.trustedProxies = const {},
    this.blockedDids = const {},
    this.blockedGames = const {},
    this.isDidBlocked,
    this.isGameBlocked,
    this.isDidWebApproved,
    this.isRealtimeEnabled,
    this.requireRealtimeGrant = false,
    this.resolveAutoService,
    int maxWorlds = 256,
    int? maxDidWebWorldsTotal,
    int maxReservedCapacity = 4096,
    this.maxWorldCapacity = 64,
    this.maxWorldsPerDid = 3,
    this.maxWorldsPerGame = 32,
    this.maxDailyGameEgressBytes,
    DateTime Function()? clock,
    int connectionsPerIpPerMinute = 60,
    Duration idleTtl = const Duration(minutes: 5),
    required WorldBuilder worldBuilder,
    this.fetchWorldRecord,
    this.authenticatePlayer,
    this.playTicketSigner,
    this.requirePlayTicket = true,
    HttpClient? httpClient,
    String defaultPdsOrigin = 'https://pds.devolve.gg',
    String plcDirectoryUrl = 'https://plc.directory',
    bool allowPrivateNetwork = false,
  }) : originGate = OriginGate(allowedOrigins),
       throttle = IpThrottle(maxPerWindow: connectionsPerIpPerMinute),
       _http =
           httpClient ??
           buildSafeHttpClient(allowPrivateNetwork: allowPrivateNetwork),
       _ownsHttp = httpClient == null,
       _allowPrivateNetwork = allowPrivateNetwork,
       maxDidWebWorldsTotal =
           maxDidWebWorldsTotal ?? ((maxWorlds ~/ 4) < 1 ? 1 : maxWorlds ~/ 4),
       _defaultPdsOrigin = defaultPdsOrigin.replaceFirst(RegExp(r'/$'), ''),
       _plcDirectoryUrl = plcDirectoryUrl.replaceFirst(RegExp(r'/$'), ''),
       _clock = clock ?? _utcNow,
       supervisor = WorldSupervisor(
         worldBuilder: worldBuilder,
         maxWorlds: maxWorlds,
         maxReservedCapacity: maxReservedCapacity,
         idleTtl: idleTtl,
       ) {
    supervisor.startTicker(hz: 60);
  }

  final OriginGate originGate;
  final IpThrottle throttle;
  final Set<String> trustedProxies;
  final Set<String> blockedDids;
  final Set<String> blockedGames;
  final bool Function(String did)? isDidBlocked;
  final bool Function(String gameUri)? isGameBlocked;
  final bool Function(String did)? isDidWebApproved;
  final bool Function(String gameUri)? isRealtimeEnabled;
  final bool requireRealtimeGrant;
  final Future<String> Function(String game, Map<String, dynamic> config)?
  resolveAutoService;

  // A build remains reserved until registration or cancellation. A policy
  // change invalidates it even if the policy changes back during startup.
  final _cancelled = <String>{};
  final _closing = <String, Future<void>>{};
  bool _allowed(String host, String game) =>
      !_closed &&
      !_didBlocked(host) &&
      !_didBlocked(_publisherDidFromGame(game) ?? '') &&
      !_gameBlocked(game) &&
      _realtimeAllowed(game) &&
      !_isDailyQuotaExceeded(game);

  void _forget(String key) {
    _sessionHost.remove(key);
    _sessionGame.remove(key);
    _sessionWorldId.remove(key);
  }

  Future<void> _evict(String key) {
    if (_waking.containsKey(key)) _cancelled.add(key);
    return _closing.putIfAbsent(
      key,
      () => supervisor.destroy(key).whenComplete(() {
        _closing.remove(key);
        if (!_waking.containsKey(key)) _forget(key);
      }),
    );
  }

  Future<void> _evictBlockedPlayers(String did) async {
    for (final world in supervisor.worlds.toList()) {
      for (final peer in world.instance.peers.toList()) {
        if (peer.identity == did) {
          await peer.transport?.close(1008, 'Access revoked');
        }
      }
    }
  }

  final int maxDidWebWorldsTotal;
  final int maxWorldCapacity;
  final int maxWorldsPerDid;
  final int maxWorldsPerGame;
  final int? maxDailyGameEgressBytes;
  final DateTime Function() _clock;

  int _egressDayKey = -1;
  final _dailyGameEgress = <String, int>{};

  static DateTime _utcNow() => DateTime.now().toUtc();

  int _utcDayKey() {
    final now = _clock().toUtc();
    return now.year * 10000 + now.month * 100 + now.day;
  }

  void _resetDailyEgressIfNeeded() {
    final day = _utcDayKey();
    if (day != _egressDayKey) {
      _egressDayKey = day;
      _dailyGameEgress.clear();
    }
  }

  /// Total outbound fan-out bytes recorded today (UTC) for [gameUri].
  int dailyEgressFor(String gameUri) {
    _resetDailyEgressIfNeeded();
    return _dailyGameEgress[gameUri] ?? 0;
  }

  bool _isDailyQuotaExceeded(String gameUri) {
    final limit = maxDailyGameEgressBytes;
    if (limit == null) return false;
    return dailyEgressFor(gameUri) >= limit;
  }

  bool _recordGameEgress(String gameUri, int bytes) {
    final limit = maxDailyGameEgressBytes;
    if (limit == null) return true;
    _resetDailyEgressIfNeeded();
    final next = (_dailyGameEgress[gameUri] ?? 0) + bytes;
    _dailyGameEgress[gameUri] = next;
    if (next > limit) {
      unawaited(destroyWorldsForGame(gameUri));
      return false;
    }
    return true;
  }

  bool _didBlocked(String did) =>
      blockedDids.contains(did) || (isDidBlocked?.call(did) ?? false);

  bool _gameBlocked(String gameUri) =>
      blockedGames.contains(gameUri) || (isGameBlocked?.call(gameUri) ?? false);

  bool _realtimeAllowed(String gameUri) =>
      !requireRealtimeGrant || (isRealtimeEnabled?.call(gameUri) ?? false);

  Future<void> destroyWorldsForDid(String did) async {
    await Future.wait([
      for (final key in _sessionHost.keys.toList())
        if (_sessionHost[key] == did ||
            _publisherDidFromGame(_sessionGame[key] ?? '') == did)
          _evict(key),
      _evictBlockedPlayers(did),
    ]);
  }

  Future<void> destroyWorldsForGame(String gameUri) async {
    await Future.wait([
      for (final key in _sessionGame.keys.toList())
        if (_sessionGame[key] == gameUri) _evict(key),
    ]);
  }

  final WorldSupervisor supervisor;
  final Future<Map<String, dynamic>?> Function(String hostDid, String rkey)?
  fetchWorldRecord;

  /// Optional player authenticator invoked before WebSocket upgrade. Returns
  /// the verified player DID (e.g. `did:plc:...`) or `null` for anonymous
  /// connections. Throw a [WorldException] to reject the connection with HTTP
  /// 401/403.
  final FutureOr<String?> Function(HttpRequest request)? authenticatePlayer;

  /// Optional short-lived play ticket verifier (`?ticket=pt_...` or
  /// `Authorization: Bearer pt_...`). Used when [authenticatePlayer] is null.
  final PlayTicketSigner? playTicketSigner;

  /// When true (the default), WebSocket joins on `/play/<hostDid>/<rkey>` must
  /// present a valid [PlayTicket] (or pass [authenticatePlayer]); ticketless
  /// anonymous connections are rejected with HTTP 401.
  final bool requirePlayTicket;
  final HttpClient _http;
  final bool _ownsHttp;
  final bool _allowPrivateNetwork;
  final String _defaultPdsOrigin;
  final String _plcDirectoryUrl;

  /// In-flight PDS world record fetches keyed by `<hostDid>/<rkey>` to coalesce
  /// concurrent HTTP lookups before per-caller admission checks.
  final _fetchingRecord = <String, Future<_ParsedWorldRecord?>>{};

  /// In-flight world creations keyed by `<hostDid>/<rkey>` to coalesce
  /// concurrent authorized first-joiners without duplicate world creation.
  final _waking = <String, Future<_LoadedPdsSession?>>{};

  /// Synchronous count of in-flight WebSocket upgrades per session key so
  /// capacity checks are atomic across `await WebSocketTransformer.upgrade`.
  final _pendingUpgrades = <String, int>{};

  /// Live PDS session ownership tracking for per-DID and per-game quotas.
  final _sessionHost = <String, String>{};
  final _sessionGame = <String, String>{};
  final _sessionWorldId = <String, String>{};

  bool _closed = false;

  static final _pdsPlayPath = RegExp(
    r'^/(play|relay|physics|wasm)/(did:[a-z]+:[A-Za-z0-9.%:_-]+)/'
    '($worldRkeyPattern)'
    r'$',
  );

  /// Returns `true` if [request] matched `/play/*`, `/relay/*`, `/physics/*`,
  /// or `/wasm/*` (whether upgraded or rejected with an HTTP error).
  Future<bool> handle(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) return false;
    final pdsMatch = _pdsPlayPath.firstMatch(request.uri.path);
    if (pdsMatch != null && isWorldRkey(pdsMatch.group(3)!)) {
      await _playPds(
        request,
        pdsMatch.group(1)!,
        pdsMatch.group(2)!,
        pdsMatch.group(3)!,
      );
      return true;
    }
    return false;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await Future.wait([for (final key in _sessionHost.keys.toList()) _evict(key)]);
    await Future.wait(_waking.values.toList());
    await supervisor.close();
    if (_ownsHttp) _http.close(force: true);
  }

  Future<void> _playPds(
    HttpRequest request,
    String route,
    String hostDid,
    String rkey,
  ) async {
    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!throttle.allow(ip)) {
      await _error(request, 429, 'quota_exceeded', 'too many attempts');
      return;
    }
    if (!originGate.allowed(request.headers.value('Origin'))) {
      await _error(request, 403, 'forbidden', 'origin not allowed');
      return;
    }
    if (_didBlocked(hostDid)) {
      await _error(request, 403, 'forbidden', 'host DID is blocked');
      return;
    }

    String? playerIdentity;
    bool? guest;
    if (authenticatePlayer != null) {
      try {
        playerIdentity = await authenticatePlayer!(request);
      } on WorldException catch (error) {
        final status = error.code == 'unauthorized' ? 401 : 403;
        await _error(request, status, error.code, error.message);
        return;
      }
    } else {
      final rawTicket = _extractTicket(request);
      if (rawTicket == null) {
        if (requirePlayTicket) {
          await _error(request, 401, 'unauthorized', 'play ticket required');
          return;
        }
      } else if (playTicketSigner != null) {
        final verified = playTicketSigner!.verify(
          rawTicket,
          expectedHostDid: hostDid,
          expectedTid: rkey,
        );
        if (verified == null) {
          await _error(request, 401, 'unauthorized', 'invalid play ticket');
          return;
        }
        playerIdentity = verified.did;
        guest = verified.guest;
      } else if (requirePlayTicket) {
        await _error(request, 401, 'unauthorized', 'play ticket required');
        return;
      }
    }

    if (_closed ||
        (playerIdentity != null && _didBlocked(playerIdentity))) {
      await _error(request, 403, 'forbidden', 'admission denied');
      return;
    }
    final worldId = '$hostDid/$rkey';
    var sessionKey = route == 'play' ? worldId : '$route/$worldId';
    final service = route == 'play' ? 'auto' : route;
    final invite = request.uri.queryParameters['invite'] ?? '';
    final loaded = await _loadPdsSession(
      hostDid,
      rkey,
      worldId,
      sessionKey,
      service: service,
      invite: invite,
      playerIdentity: playerIdentity,
      guest: guest,
    );
    if (loaded == null) {
      await _error(request, 404, 'not_found', 'session not found or expired');
      return;
    }
    if (loaded.rejectedCode != null) {
      await _error(
        request,
        loaded.rejectedStatus!,
        loaded.rejectedCode!,
        loaded.rejectedMessage!,
      );
      return;
    }

    final session = loaded.session!;
    sessionKey = session.key;
    bool permitted() {
      final game = _sessionGame[sessionKey];
      return game != null &&
          !_cancelled.contains(sessionKey) &&
          !_closing.containsKey(sessionKey) &&
          _allowed(hostDid, game) &&
          (playerIdentity == null || !_didBlocked(playerIdentity)) &&
          (session.expiresAt?.isAfter(_clock()) ?? true);
    }

    if (!permitted()) {
      await _error(request, 403, 'forbidden', 'world unavailable');
      return;
    }
    if (!session.admits(playerIdentity, guest)) {
      await _error(request, 403, 'forbidden', 'caller denied by release');
      return;
    }
    final pending = _pendingUpgrades[sessionKey] ?? 0;
    final replacingPeer =
        playerIdentity != null && session.instance.hasPeer(playerIdentity);
    if (pending >= session.capacity ||
        (!replacingPeer &&
            session.connectedPeerCount + pending >= session.capacity)) {
      await _error(request, 503, 'session_full', 'session is at capacity');
      return;
    }
    // Synchronously reserve the slot before awaiting WebSocket upgrade.
    _pendingUpgrades[sessionKey] = pending + 1;
    try {
      final WebSocket socket;
      try {
        socket = await upgradeBoundedWebSocket(
          request,
          maxMessageBytes: 64 * 1024,
        );
      } on WebSocketException {
        return;
      }
      if (!permitted() || !identical(session, supervisor.world(sessionKey))) {
        await socket.close(1008, 'World changed during admission');
        return;
      }
      final instance = session.instance;
      final connection = ServerWebSocketConnection(
        socket,
        maxMessagesPerSecond: instance.maxInboundMessagesPerSecond,
        maxBytesPerSecond: instance.maxInboundBytesPerSecond > 0
            ? instance.maxInboundBytesPerSecond
            : ServerWebSocketConnection.defaultMaxBytesPerSecond,
      );
      connection.start();
      final qp = request.uri.queryParameters;
      await supervisor
          .attach(
            sessionKey,
            connection,
            identity: playerIdentity,
            guest: guest,
            session: qp['session'],
          )
          .catchError((Object _) => null);
    } finally {
      final next = (_pendingUpgrades[sessionKey] ?? 1) - 1;
      if (next <= 0) {
        _pendingUpgrades.remove(sessionKey);
      } else {
        _pendingUpgrades[sessionKey] = next;
      }
    }
  }

  static String? _extractTicket(HttpRequest request) {
    final query = request.uri.queryParameters['ticket']?.trim();
    if (query != null && query.isNotEmpty) return query;
    final auth = request.headers.value(HttpHeaders.authorizationHeader)?.trim();
    if (auth != null && auth.startsWith('Bearer ')) {
      final token = auth.substring('Bearer '.length).trim();
      if (token.isNotEmpty) return token;
    }
    return null;
  }

  static _LoadedPdsSession? _checkAdmission({
    required String invite,
    required String? inviteHash,
    required String? playerIdentity,
    required Set<String>? allowedDids,
  }) {
    if (inviteHash != null) {
      final digest = crypto.sha256.convert(utf8.encode(invite)).toString();
      if (invite.isEmpty || digest != inviteHash) {
        return const _LoadedPdsSession.rejected(
          403,
          'forbidden',
          'invalid session invite',
        );
      }
    }
    if (allowedDids != null && !allowedDids.contains(playerIdentity)) {
      return const _LoadedPdsSession.rejected(
        403,
        'forbidden',
        'player is not allowed in this world',
      );
    }
    return null;
  }

  Future<_LoadedPdsSession?> _loadPdsSession(
    String hostDid,
    String rkey,
    String worldId,
    String sessionKey, {
    required String service,
    required String invite,
    required String? playerIdentity,
    required bool? guest,
  }) async {
    final parsed = await _fetchParsedWorldRecord(hostDid, rkey, worldId);
    if (parsed == null) return null;
    if (parsed.rejectedCode != null) {
      return _LoadedPdsSession.rejected(
        parsed.rejectedStatus,
        parsed.rejectedCode,
        parsed.rejectedMessage,
      );
    }

    // Enforce inviteHash and allowedDids per-caller BEFORE waking any Wasm
    // instance or reserving per-DID / per-game world quotas.
    final denied = _checkAdmission(
      invite: invite,
      inviteHash: parsed.inviteHash,
      playerIdentity: playerIdentity,
      allowedDids: parsed.allowedDids,
    );
    if (denied != null) return denied;

    if (service == 'auto' && resolveAutoService != null) {
      try {
        service = await resolveAutoService!(
          parsed.gameUri!,
          parsed.sessionConfig!,
        );
        sessionKey = '$service/$worldId';
      } catch (_) {
        return const _LoadedPdsSession.rejected(
          503,
          'release_unavailable',
          'release unavailable',
        );
      }
    }
    if (!_allowed(hostDid, parsed.gameUri!) ||
        _closing.containsKey(sessionKey) ||
        _cancelled.contains(sessionKey)) {
      return const _LoadedPdsSession.rejected(
        403,
        'forbidden',
        'world unavailable',
      );
    }
    final existing = supervisor.world(sessionKey);
    if (existing != null) {
      if (_sessionGame[sessionKey] != parsed.gameUri) {
        return const _LoadedPdsSession.rejected(
          409,
          'world_changed',
          'world game changed while this instance was running',
        );
      }
      return _LoadedPdsSession(existing);
    }

    // A concurrent caller may have failed the release's admission check.
    // Don't apply their rejection to a different signed identity.
    final waking = _waking[sessionKey];
    if (waking != null) {
      final result = await waking;
      if (result?.rejectedCode != 'caller_denied') {
        if (result?.session != null &&
            _sessionGame[sessionKey] != parsed.gameUri) {
          return const _LoadedPdsSession.rejected(
            409,
            'world_changed',
            'world game changed while this instance was starting',
          );
        }
        return result;
      }
    }
    return _wakeWorld(hostDid, worldId, sessionKey, service, parsed, (
      identity: playerIdentity,
      guest: guest,
    ));
  }

  Future<_ParsedWorldRecord?> _fetchParsedWorldRecord(
    String hostDid,
    String rkey,
    String sessionKey,
  ) => _fetchingRecord.putIfAbsent(sessionKey, () async {
    try {
      final record = await (fetchWorldRecord != null
          ? fetchWorldRecord!(hostDid, rkey)
          : _defaultFetchRecord(hostDid, rkey));
      if (record == null) return null;
      final WorldRecord world;
      try {
        world = WorldRecord.fromJson(WorldId(hostDid, rkey), record);
      } on FormatException catch (error) {
        return _ParsedWorldRecord.rejected(
          400,
          'invalid_config',
          error.message,
        );
      }
      if (world.status == WorldStatus.paused) {
        return const _ParsedWorldRecord.rejected(
          403,
          'world_paused',
          'world is paused',
        );
      }
      final expiresAt = world.expiresAt;
      if (expiresAt != null && !expiresAt.isAfter(_clock().toUtc())) {
        return null;
      }
      final gameUri = world.gameUri;
      if (gameUri != null && _gameBlocked(gameUri)) {
        return const _ParsedWorldRecord.rejected(
          403,
          'forbidden',
          'game is blocked',
        );
      }
      if (gameUri != null && !_realtimeAllowed(gameUri)) {
        return const _ParsedWorldRecord.rejected(
          403,
          'realtime_not_enabled',
          'managed realtime is not enabled for this game',
        );
      }
      if (gameUri != null && _isDailyQuotaExceeded(gameUri)) {
        return const _ParsedWorldRecord.rejected(
          429,
          'daily_quota_exceeded',
          'game daily egress budget exceeded',
        );
      }
      final rawConfig = world.config;
      if (rawConfig is Map && rawConfig.containsKey('game')) {
        if (rawConfig['game'] != gameUri) {
          return const _ParsedWorldRecord.rejected(
            400,
            'invalid_config',
            'config.game must match record.game',
          );
        }
      }
      if (gameUri == null) {
        return const _ParsedWorldRecord.rejected(
          400,
          'invalid_config',
          'worlds require a top-level game URI',
        );
      }
      final capacity = (world.capacity ?? maxWorldCapacity.clamp(1, 16)).clamp(
        1,
        maxWorldCapacity.clamp(1, 64),
      );
      final Map<String, dynamic> sessionConfig;
      if (rawConfig is Map) {
        sessionConfig = Map<String, dynamic>.from(rawConfig);
        final rawCap = sessionConfig['capacity'];
        sessionConfig['capacity'] = (rawCap is int ? rawCap : capacity).clamp(
          1,
          maxWorldCapacity.clamp(1, 64),
        );
        sessionConfig['game'] = gameUri;
      } else {
        sessionConfig = {'capacity': capacity, 'game': gameUri};
      }
      return _ParsedWorldRecord(
        gameUri: gameUri,
        expiresAt: expiresAt,
        inviteHash: world.inviteHash,
        allowedDids: world.allowedDids,
        sessionConfig: sessionConfig,
      );
    } on FormatException {
      return null;
    } finally {
      _fetchingRecord.remove(sessionKey);
    }
  });

  Future<_LoadedPdsSession?> _wakeWorld(
    String hostDid,
    String worldId,
    String sessionKey,
    String service,
    _ParsedWorldRecord parsed,
    WorldCaller caller,
  ) => _waking.putIfAbsent(sessionKey, () async {
    try {
      final gameUri = parsed.gameUri!;
      _pruneDeadSessionMaps();
      final existingNow = supervisor.world(sessionKey);
      var reservedSlot = false;
      if (existingNow == null) {
        // Using multiple capability endpoints (e.g. /relay + /physics) on the
        // same World counts as a single World toward per-DID and per-game caps.
        final worldAlreadyActive = _sessionWorldId.values.contains(worldId);
        // Official publisher Worlds (hostDid == game's publisherDid) draw from
        // the Game quota rather than the per-player DID quota.
        final isOfficialWorld = _publisherDidFromGame(gameUri) == hostDid;
        if (!worldAlreadyActive && !isOfficialWorld) {
          final hostWorlds = <String>{};
          for (final entry in _sessionHost.entries) {
            if (entry.value != hostDid) continue;
            final otherGame = _sessionGame[entry.key];
            if (otherGame != null &&
                _publisherDidFromGame(otherGame) == hostDid) {
              continue;
            }
            hostWorlds.add(_sessionWorldId[entry.key] ?? entry.key);
          }
          if (hostWorlds.length >= maxWorldsPerDid) {
            return const _LoadedPdsSession.rejected(
              429,
              'quota_exceeded',
              'host DID has too many active sessions',
            );
          }
        }
        if (!worldAlreadyActive &&
            hostDid.startsWith('did:web:') &&
            !(isDidWebApproved?.call(hostDid) ?? false)) {
          final didWebWorlds = <String>{};
          for (final entry in _sessionHost.entries) {
            final d = entry.value;
            if (d.startsWith('did:web:') &&
                !(isDidWebApproved?.call(d) ?? false)) {
              didWebWorlds.add(_sessionWorldId[entry.key] ?? entry.key);
            }
          }
          if (didWebWorlds.length >= maxDidWebWorldsTotal) {
            return const _LoadedPdsSession.rejected(
              429,
              'quota_exceeded',
              'unapproved did:web world quota reached',
            );
          }
        }
        if (!worldAlreadyActive) {
          final gameWorlds = <String>{};
          for (final entry in _sessionGame.entries) {
            if (entry.value == gameUri) {
              gameWorlds.add(_sessionWorldId[entry.key] ?? entry.key);
            }
          }
          if (gameWorlds.length >= maxWorldsPerGame) {
            return const _LoadedPdsSession.rejected(
              429,
              'quota_exceeded',
              'game has too many active sessions on this server',
            );
          }
        }
        // Reserve per-DID and per-game quota slots synchronously before
        // awaiting async world creation to close TOCTOU races.
        _sessionHost[sessionKey] = hostDid;
        _sessionGame[sessionKey] = gameUri;
        _sessionWorldId[sessionKey] = worldId;
        reservedSlot = true;
      }
      final SupervisedWorld session;
      final wakeConfig = <String, dynamic>{
        ...parsed.sessionConfig!,
        'service': service,
        'ownerDid': hostDid,
        'worldId': worldId,
      };
      try {
        session =
            existingNow ??
            await supervisor.createWorldAsync(
              worldKey: sessionKey,
              worldId: worldId,
              config: wakeConfig,
              caller: caller,
              game: gameUri,
              destroyOnIdle: true,
              expiresAt: parsed.expiresAt,
            );
      } catch (_) {
        if (reservedSlot) {
          _sessionHost.remove(sessionKey);
          _sessionGame.remove(sessionKey);
          _sessionWorldId.remove(sessionKey);
        }
        rethrow;
      }
      if (_cancelled.contains(sessionKey) ||
          !_allowed(hostDid, gameUri) ||
          !(parsed.expiresAt?.isAfter(_clock()) ?? true)) {
        await supervisor.destroy(sessionKey);
        _forget(sessionKey);
        return const _LoadedPdsSession.rejected(
          403,
          'forbidden',
          'world unavailable',
        );
      }
      if (existingNow == null && maxDailyGameEgressBytes != null) {
        final previousHook = session.instance.onOutboundBytes;
        session.instance.onOutboundBytes = (bytes) {
          if (previousHook != null && !previousHook(bytes)) return false;
          return _recordGameEgress(gameUri, bytes);
        };
      }
      return _LoadedPdsSession(session);
    } on FormatException {
      return null;
    } on WorldException catch (error) {
      if (error.code == 'invalid_config') {
        return _LoadedPdsSession.rejected(400, error.code, error.message);
      }
      if (error.code == 'forbidden' ||
          error.code == 'caller_denied' ||
          error.code == 'capability_not_enabled') {
        return _LoadedPdsSession.rejected(403, error.code, error.message);
      }
      if (error.code == 'quota_exceeded' ||
          error.code == 'server_busy' ||
          error.code == 'authority_unavailable') {
        return _LoadedPdsSession.rejected(503, error.code, error.message);
      }
      return null;
    } finally {
      _waking.remove(sessionKey);
      _cancelled.remove(sessionKey);
      if (supervisor.world(sessionKey) == null) _forget(sessionKey);
    }
  });

  Future<String?> _resolvePdsOrigin(String hostDid) => resolvePdsOrigin(
    _http,
    hostDid,
    plcDirectoryUrl: _plcDirectoryUrl,
    allowPrivateNetwork: _allowPrivateNetwork,
  );

  Future<Map<String, dynamic>?> _getJsonObject(Uri uri) async {
    try {
      final response = await boundedPublicGet(
        _http,
        uri,
        allowPrivateNetwork: _allowPrivateNetwork,
        maxBytes: 64 * 1024,
      );
      final bytes = response.bytes;
      if (bytes == null) return null;
      final parsed = jsonDecode(utf8.decode(bytes));
      return parsed is Map<String, dynamic> ? parsed : null;
    } catch (_) {
      return null;
    }
  }

  Future<Map<String, dynamic>?> _defaultFetchRecord(
    String hostDid,
    String rkey,
  ) async {
    final pdsOrigin = await _resolvePdsOrigin(hostDid) ?? _defaultPdsOrigin;
    final pdsUri = Uri.tryParse(pdsOrigin);
    if (pdsUri == null ||
        pdsUri.host.isEmpty ||
        pdsUri.userInfo.isNotEmpty ||
        (!_allowPrivateNetwork && pdsUri.scheme != 'https') ||
        (pdsUri.scheme != 'https' && pdsUri.scheme != 'http')) {
      return null;
    }
    final uri = pdsUri.replace(
      path: '/xrpc/com.atproto.repo.getRecord',
      queryParameters: {
        'repo': hostDid,
        'collection': worldCollection,
        'rkey': rkey,
      },
    );
    final parsed = await _getJsonObject(uri);
    if (parsed != null && parsed['value'] is Map) {
      return Map<String, dynamic>.from(parsed['value'] as Map);
    }
    return null;
  }

  void _pruneDeadSessionMaps() {
    for (final key in _sessionHost.keys.toList()) {
      if (!_waking.containsKey(key) &&
          !_closing.containsKey(key) &&
          supervisor.world(key) == null) {
        _forget(key);
      }
    }
  }

  static String? _publisherDidFromGame(String gameUri) {
    if (!gameUri.startsWith('at://')) return null;
    final rest = gameUri.substring(5);
    final slash = rest.indexOf('/');
    if (slash <= 0) return null;
    final did = rest.substring(0, slash);
    return did.startsWith('did:') ? did : null;
  }

  Future<void> _error(
    HttpRequest request,
    int status,
    String code,
    String message,
  ) async {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({
        'error': {'code': code, 'message': message},
      }),
    );
    await request.response.close();
  }
}

class _ParsedWorldRecord {
  const _ParsedWorldRecord({
    required this.gameUri,
    required this.expiresAt,
    required this.inviteHash,
    required this.allowedDids,
    required this.sessionConfig,
  }) : rejectedStatus = null,
       rejectedCode = null,
       rejectedMessage = null;

  const _ParsedWorldRecord.rejected(
    this.rejectedStatus,
    this.rejectedCode,
    this.rejectedMessage,
  ) : gameUri = null,
      expiresAt = null,
      inviteHash = null,
      allowedDids = null,
      sessionConfig = null;

  final String? gameUri;
  final DateTime? expiresAt;
  final String? inviteHash;
  final Set<String>? allowedDids;
  final Map<String, dynamic>? sessionConfig;
  final int? rejectedStatus;
  final String? rejectedCode;
  final String? rejectedMessage;
}

class _LoadedPdsSession {
  const _LoadedPdsSession(this.session)
    : rejectedStatus = null,
      rejectedCode = null,
      rejectedMessage = null;

  const _LoadedPdsSession.rejected(
    this.rejectedStatus,
    this.rejectedCode,
    this.rejectedMessage,
  ) : session = null;

  final SupervisedWorld? session;
  final int? rejectedStatus;
  final String? rejectedCode;
  final String? rejectedMessage;
}
