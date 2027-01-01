import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publishing/wasm_abi.dart';
import 'package:devolve_realtime/devolve_realtime.dart';

import 'authority.dart';
import 'common.dart';
import 'wasm_host.dart';
import 'wasm_module_loader.dart';

export 'package:devolve_publishing/wasm_abi.dart'
    show
        wasmTagJoin,
        wasmTagLeave,
        wasmTagInput,
        wasmTagReconnect,
        wasmFlagSend,
        wasmFlagWriteRecords,
        wasmFlagCheckpointBytes,
        wasmFlagSendBatch,
        wasmFlagWake;

bool _roomAdmits(
  Set<String>? allowed,
  String? scope,
  String? identity,
  bool? guest,
) {
  if (allowed == null) return true;
  if (identity == null || scope == null) return false;
  if (allowed.contains(identity)) return true;
  if (allowed.contains('publisher') && identity == scope.split('/')[1]) {
    return true;
  }
  // A ticket without a signed account type cannot satisfy a role-specific rule.
  if (guest == null) return allowed.containsAll(['player', 'guest']);
  return allowed.contains(guest ? 'guest' : 'player');
}

/// Validated configuration for a Wasm-backed world (`template: 'wasm'`).
class WasmWorldConfig {
  const WasmWorldConfig({
    required this.capacity,
    required this.tickHz,
    this.scope,
    this.release,
    this.blob,
    this.moduleBase64,
  });

  factory WasmWorldConfig.fromJson(Map<String, dynamic> json) {
    final rawCapacity = json['capacity'];
    final capacity = rawCapacity is int ? rawCapacity : 8;
    if (capacity < 1 || capacity > 64) {
      throw const FormatException('capacity must be between 1 and 64');
    }
    final rawTickHz = json['tickHz'];
    final tickHz = rawTickHz is int ? rawTickHz : 0;
    if (tickHz < 0 || tickHz > 60) {
      throw const FormatException('tickHz must be between 0 and 60');
    }
    final release = json['release'];
    if (release != null && (release is! String || release.isEmpty)) {
      throw const FormatException('release must be a non-empty string');
    }
    final blob = json['blob'];
    if (blob != null && (blob is! String || blob.isEmpty)) {
      throw const FormatException('blob must be a non-empty CID string');
    }
    final module = json['module'];
    if (module != null && (module is! String || module.isEmpty)) {
      throw const FormatException('module must be a non-empty base64 string');
    }
    return WasmWorldConfig(
      capacity: capacity,
      tickHz: tickHz,
      // Never allow inline Wasm modules to persist state or write authority
      // records under any game's authority scope.
      scope: module != null ? null : _deriveScope(json),
      release: release as String?,
      blob: blob as String?,
      moduleBase64: module as String?,
    );
  }

  static String? _deriveScope(Map<String, dynamic> json) {
    final game = json['game'];
    if (game is String && game.startsWith('at://')) {
      final parts = game.substring('at://'.length).split('/');
      if (parts.length == 3 &&
          parts[0].startsWith('did:') &&
          parts[1] == 'gg.devolve.game.catalog' &&
          parts[2].isNotEmpty) {
        return 'g/${parts[0]}/${parts[2]}';
      }
    }
    return null;
  }

  /// Maximum simultaneous players (1..64).
  final int capacity;

  /// Fixed tick rate for `on_step` (`0` = event-driven, no idle ticks;
  /// `1..60` = periodic Wasm ticks).
  final int tickHz;

  /// Game authority scope (`g/<publisherDid>/<slug>`) used for unified ATProto
  /// `records` persistence.
  final String? scope;

  /// Published release CID used to resolve the Wasm module.
  final String? release;

  /// Published `.wasm` blob CID on the publisher's PDS.
  final String? blob;

  /// Optional inline base64 Wasm module (for local dev / tests).
  final String? moduleBase64;
}

/// Callback that loads verified Wasm module bytes for a `template: 'wasm'`
/// world config.
typedef WasmModuleLoader =
    Future<List<int>> Function(Map<String, dynamic> config);

/// Restored private world checkpoint loaded from the authority service on wake.
class RestoredWorldState {
  const RestoredWorldState({required this.bytes, required this.isBinary});
  final Uint8List bytes;
  final bool isBinary;
}

/// Unified persistence seam for private Wasm world checkpoints and public
/// ATProto authority records.
abstract interface class WasmWorldPersistence {
  Future<void> ensureGameAuthority(String scope);
  Future<RestoredWorldState?> loadWorldState(String scope, String worldKey);
  Future<void> saveCheckpoint(
    String scope,
    String worldKey,
    Uint8List bytes, {
    bool isBinary = true,
    bool flush = false,
  });
  Future<void> writeRecords(
    String scope,
    String worldKey,
    List<Map<String, dynamic>> writes, {
    bool flush = false,
  });
}

/// Stores private Wasm sleep/wake checkpoints in `authority.db` and commits
/// custom game records to the game authority's PDS via the authority service.
class AuthorityWorldPersistence implements WasmWorldPersistence {
  AuthorityWorldPersistence(this.authorities);

  final Authorities authorities;

  static const int maxWorldStateBytes = 64 * 1024;
  static const int maxRecordBytes = 16 * 1024;
  static const int maxRecordsPerStep = 8;
  static const int worldStateMinIntervalMs = 5000;
  static const int maxRecordsPerWorldHourly = 30;
  static const int maxRecordsPerScopeHourly = 200;
  static final RegExp _rkeyPattern = RegExp(r'^[A-Za-z0-9._:~-]{1,128}$');

  final _lastStateWriteMs = <String, int>{};
  final _pendingCheckpoint = <String, ({Uint8List bytes, bool isBinary})>{};
  final _worldWriteTimes = <String, List<int>>{};
  final _scopeWriteTimes = <String, List<int>>{};

  @override
  Future<void> ensureGameAuthority(String scope) =>
      authorities.ensureGameAuthority(scope);

  @override
  Future<RestoredWorldState?> loadWorldState(
    String scope,
    String worldKey,
  ) async {
    final saved = await authorities.loadCheckpoint(scope, worldKey);
    if (saved == null) return null;
    return RestoredWorldState(bytes: saved.bytes, isBinary: saved.isBinary);
  }

  @override
  Future<void> saveCheckpoint(
    String scope,
    String worldKey,
    Uint8List bytes, {
    bool isBinary = true,
    bool flush = false,
  }) async {
    if (bytes.length > maxWorldStateBytes) {
      throw const Refused(413, 'World checkpoint exceeds 64 KiB limit.');
    }
    await _flushOrBufferCheckpoint(scope, worldKey, (
      bytes: Uint8List.fromList(bytes),
      isBinary: isBinary,
    ), flush: flush);
  }

  Future<void> _flushOrBufferCheckpoint(
    String scope,
    String worldKey,
    ({Uint8List bytes, bool isBinary})? incoming, {
    required bool flush,
  }) async {
    final bucketKey = '$scope::$worldKey';
    final toFlush =
        incoming ?? (flush ? _pendingCheckpoint.remove(bucketKey) : null);
    if (toFlush == null) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final last = _lastStateWriteMs[bucketKey];
    if (!flush && last != null && nowMs - last < worldStateMinIntervalMs) {
      _pendingCheckpoint[bucketKey] = toFlush;
      if (_pendingCheckpoint.length > 1024) {
        _pendingCheckpoint.remove(_pendingCheckpoint.keys.first);
      }
      return;
    }
    _pendingCheckpoint.remove(bucketKey);
    if (_lastStateWriteMs.length >= 1024) {
      _lastStateWriteMs.remove(_lastStateWriteMs.keys.first);
    }
    _lastStateWriteMs[bucketKey] = nowMs;
    await authorities.saveCheckpoint(
      scope,
      worldKey,
      toFlush.bytes,
      isBinary: toFlush.isBinary,
    );
  }

  @override
  Future<void> writeRecords(
    String scope,
    String worldKey,
    List<Map<String, dynamic>> writes, {
    bool flush = false,
  }) async {
    if (writes.length > maxRecordsPerStep) {
      throw const Refused(400, 'Too many records in a single step (max 8).');
    }

    final bucketKey = '$scope::$worldKey';
    ({Uint8List bytes, bool isBinary})? jsonCheckpoint;
    final customWrites = <Json>[];

    for (final item in writes) {
      final rawCollection = item['collection'];
      final value = item['value'];

      if (rawCollection == null ||
          (rawCollection is String && rawCollection.isEmpty)) {
        final encoded = Uint8List.fromList(utf8.encode(jsonEncode(value)));
        if (encoded.length > maxWorldStateBytes) {
          throw const Refused(413, 'World checkpoint exceeds 64 KiB limit.');
        }
        jsonCheckpoint = (bytes: encoded, isBinary: false);
        continue;
      }

      if (!approvedCollection(rawCollection)) {
        throw const Refused(400, 'Invalid authority record collection.');
      }
      final collection = rawCollection as String;
      if (value is! Map) {
        throw const Refused(
          400,
          'Authority record value must be a JSON object.',
        );
      }
      final rkey =
          item['rkey'] as String? ??
          fingerprint([scope, worldKey, collection, value]);
      if (!_rkeyPattern.hasMatch(rkey)) {
        throw const Refused(400, 'Invalid record key.');
      }
      final payload = Map<String, dynamic>.from(value);
      payload[r'$type'] ??= collection;
      payload['world'] ??= worldKey;
      payload['writtenAt'] ??= DateTime.now().toUtc().toIso8601String();
      if (utf8.encode(jsonEncode(payload)).length > maxRecordBytes) {
        throw const Refused(413, 'Authority record exceeds 16 KiB limit.');
      }
      customWrites.add({
        'collection': collection,
        'rkey': rkey,
        'value': payload,
      });
    }

    await _flushOrBufferCheckpoint(
      scope,
      worldKey,
      jsonCheckpoint,
      flush: flush,
    );

    if (customWrites.isEmpty) return;

    final now = nowSeconds();
    final cutoff = now - 3600;
    final worldTimes = _worldWriteTimes.putIfAbsent(bucketKey, () => <int>[])
      ..removeWhere((t) => t <= cutoff);
    if (worldTimes.length + customWrites.length > maxRecordsPerWorldHourly) {
      throw const Refused(429, 'World record write budget exceeded.');
    }
    final scopeTimes = _scopeWriteTimes.putIfAbsent(scope, () => <int>[])
      ..removeWhere((t) => t <= cutoff);
    if (scopeTimes.length + customWrites.length > maxRecordsPerScopeHourly) {
      throw const Refused(429, 'Game record write budget exceeded.');
    }
    for (var i = 0; i < customWrites.length; i++) {
      worldTimes.add(now);
      scopeTimes.add(now);
    }
    if (_worldWriteTimes.length > 2048) {
      _worldWriteTimes.remove(_worldWriteTimes.keys.first);
    }
    if (_scopeWriteTimes.length > 1024) {
      _scopeWriteTimes.remove(_scopeWriteTimes.keys.first);
    }

    await authorities.commitRecords(scope, worldKey, customWrites);
  }
}

/// Builds Wasm ABI v2 world instances for [WorldSupervisor] / [RealtimeServer].
class WasmAuthorityFactory {
  WasmAuthorityFactory({
    WasmHostPool? pool,
    WasmHost? host,
    required this.loadModule,
    this.loadVerified,
    this.requestHttp,
    this.persistence,
    this.resumeGrace = const Duration(seconds: 15),
    this.maxInboundMessagesPerSecond = WorldInstance.defaultMaxPacketsPerSecond,
    this.maxInboundBytesPerSecond = 0,
    this.maxOutboundFanoutBytesPerSecond = 0,
    this.onFatalError,
    int Function()? nowEpochMs,
    int Function()? nowMonotonicUs,
  }) : assert(pool != null || host != null, 'Supply pool or host'),
       _pool = pool,
       _singleHost = host,
       _nowEpochMs = nowEpochMs,
       _nowMonotonicUs = nowMonotonicUs;

  final WasmHostPool? _pool;
  final WasmHost? _singleHost;
  final WasmModuleLoader loadModule;
  final Future<VerifiedRoomModule> Function(Json)? loadVerified;
  final Future<Json> Function(String, Json, String?)? requestHttp;
  final WasmWorldPersistence? persistence;
  final Duration resumeGrace;
  final int maxInboundMessagesPerSecond;
  final int maxInboundBytesPerSecond;
  final int maxOutboundFanoutBytesPerSecond;
  final int Function()? _nowEpochMs;
  final int Function()? _nowMonotonicUs;

  /// Invoked when a Wasm guest traps or exhausts fuel so the supervisor can
  /// destroy the world cleanly.
  void Function(String worldKey)? onFatalError;

  static int _nextInstanceId = 0;

  static Uint8List? _encodeInitPayload(Object? rawInit) {
    if (rawInit == null) return null;
    final Uint8List bytes;
    if (rawInit is Uint8List) {
      bytes = rawInit;
    } else if (rawInit is Map &&
        rawInit.length == 1 &&
        rawInit[r'$bytes'] is String) {
      try {
        bytes = Uint8List.fromList(base64Decode(rawInit[r'$bytes'] as String));
      } on FormatException {
        throw const WorldException(
          'invalid_config',
          r'config.init.$bytes must be valid base64.',
        );
      }
    } else {
      bytes = Uint8List.fromList(utf8.encode(jsonEncode(rawInit)));
    }
    if (bytes.length > wasmMaxWorldEventBytes) {
      throw const WorldException(
        'invalid_config',
        'World init payload exceeds 16 KiB limit.',
      );
    }
    return bytes;
  }

  Future<BuiltWorld> build(
    String worldKey,
    Map<String, dynamic> config, {
    WorldCaller? caller,
    ResolvedRoomWorkerCapability? roomWorker,
  }) async {
    final canonicalWorldKey = (config['worldId'] as String?) ?? worldKey;
    var parsed = WasmWorldConfig.fromJson(config);
    void requireCaller(Set<String>? allowed) {
      if (!_roomAdmits(
        allowed,
        parsed.scope,
        caller?.identity,
        caller?.guest,
      )) {
        throw const WorldException(
          'caller_denied',
          'Caller denied by release.',
        );
      }
    }

    requireCaller(roomWorker?.callers);

    final initBytes = _encodeInitPayload(config['init']);
    final verified = await loadVerified?.call(config);
    if (roomWorker != null && verified != null && verified.roomWorker == null) {
      throw const WorldException(
        'capability_not_enabled',
        'Game release no longer declares the stateful-worker service.',
      );
    }
    final policy = verified?.roomWorker ?? roomWorker;
    final grants = verified?.rules ?? const <Map<String, dynamic>>[];
    Map? legacyRoom;
    if (grants.isNotEmpty) {
      if (parsed.scope == null ||
          verified?.scope != parsed.scope ||
          requestHttp == null) {
        throw const FormatException(
          'Missing HTTP authority for published game',
        );
      }
      legacyRoom = grants.first['world'] as Map;
    }
    final callers =
        policy?.callers ??
        (legacyRoom == null ? null : Set<String>.from(legacyRoom['callers']));
    requireCaller(callers);
    final maxCapacity = policy?.maxCapacity ?? legacyRoom?['capacity'] as int?;
    final tickHz = policy?.tickHz ?? legacyRoom?['tickHz'] as int?;
    if (maxCapacity != null || tickHz != null) {
      parsed = WasmWorldConfig.fromJson({
        ...config,
        'capacity': parsed.capacity.clamp(1, maxCapacity ?? 64),
        'tickHz': tickHz ?? parsed.tickHz,
      });
    }
    final moduleBytes = verified?.bytes ?? await loadModule(config);
    if (moduleBytes.isEmpty) {
      throw const FormatException('Wasm module is empty');
    }
    RestoredWorldState? saved;
    final scope = parsed.scope;
    if (scope != null && persistence != null) {
      try {
        await persistence!.ensureGameAuthority(scope);
        saved = await persistence!.loadWorldState(scope, canonicalWorldKey);
      } catch (error) {
        if (error is Refused && error.status == 403) {
          throw const WorldException('forbidden', 'Game authority is blocked.');
        }
        final detail = error is Refused
            ? '${error.status} ${error.message}'
            : error;
        stderr.writeln(
          'worker-runtime: authority setup failed for $scope: $detail',
        );
        throw const WorldException(
          'authority_unavailable',
          'Game authority is unavailable. Retry joining the world.',
        );
      }
    }
    final assignedHost =
        _pool?.acquire(isolated: grants.isNotEmpty) ?? _singleHost!;
    final instanceId = (_nextInstanceId = (_nextInstanceId + 1) & 0x7fffffff);
    try {
      await assignedHost.openInstance(
        instanceId,
        moduleBytes,
        init: initBytes,
        http: grants,
      );
    } catch (error) {
      await _pool?.release(assignedHost);
      if (error is! WasmFailure) rethrow;
      if (error.message == 'Instance limit reached') {
        throw const WorldException(
          'server_busy',
          'Wasm instance host is at capacity.',
        );
      }
      throw WorldException('invalid_worker', error.message);
    }

    if (saved != null) {
      try {
        await assignedHost.restoreInstance(instanceId, saved.bytes);
      } catch (_) {
        try {
          await assignedHost.closeInstance(instanceId);
        } finally {
          await _pool?.release(assignedHost);
        }
        throw const WorldException(
          'authority_unavailable',
          'Could not restore the saved world. Retry joining the world.',
        );
      }
    }

    final authority = WasmWorldAuthority(
      host: assignedHost,
      pool: _pool,
      instanceId: instanceId,
      worldKey: canonicalWorldKey,
      config: parsed,
      callers: callers,
      http: verified == null || verified.scope == null || requestHttp == null
          ? null
          : (index, body) =>
                requestHttp!(verified.scope!, verified.rules[index], body),
      persistence: persistence,
      onFatalError: (_) => onFatalError?.call(worldKey),
      nowEpochMs: _nowEpochMs,
      nowMonotonicUs: _nowMonotonicUs,
    );
    final hubHz = parsed.tickHz == 0 ? 10 : parsed.tickHz;
    return (
      instance: WorldInstance(
        authority,
        simulationHz: hubHz,
        resumeGrace: resumeGrace,
        maxInboundMessagesPerSecond: maxInboundMessagesPerSecond,
        maxInboundBytesPerSecond: maxInboundBytesPerSecond,
        maxOutboundFanoutBytesPerSecond: maxOutboundFanoutBytesPerSecond,
      ),
      destroyOnIdle: true,
      onDispose: authority.closeHostInstance,
    );
  }
}

typedef _QueuedEvent = ({int tag, int slot, int receivedUs, Uint8List payload});

/// Bridges a live Wasmtime ABI v2 instance in [WasmHost] to [WorldModule]
/// with arrival-ordered tick batches, [SlotMask] targeted routing, and
/// per-world outbound bandwidth budgets.
class WasmWorldAuthority implements WorldModule, WorldAdmission {
  WasmWorldAuthority({
    required this.host,
    this.pool,
    required this.instanceId,
    required this.worldKey,
    required this.config,
    this.http,
    this.callers,
    this.persistence,
    this.onFatalError,
    int Function()? nowEpochMs,
    int Function()? nowMonotonicUs,
  }) : _nowEpochMs =
           nowEpochMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       _nowMonotonicUs = nowMonotonicUs ?? _startMonotonicClock();

  final WasmHost host;
  final WasmHostPool? pool;
  final int instanceId;
  final String worldKey;
  final WasmWorldConfig config;
  final Future<Json> Function(int, String?)? http;
  final Set<String>? callers;
  int _pendingHttp = 0;
  int _httpMinute = -1;
  int _httpAttempts = 0;

  @override
  bool admits(String? identity, bool? guest) =>
      _roomAdmits(callers, config.scope, identity, guest);

  final WasmWorldPersistence? persistence;
  final void Function(String worldKey)? onFatalError;
  final int Function() _nowEpochMs;
  final int Function() _nowMonotonicUs;

  static const int maxInputsPerPlayerPerStep = 2;
  static const int maxBatchBytes = wasmMaxWorldEventBytes;
  static const int maxBroadcastBytesPerSecond = 256 * 1024;
  static const int maxFanoutBytesPerSecond = 8 * 1024 * 1024;

  int get _maxInputBytes => config.tickHz > 0 ? 1024 : 8192;
  int get _maxSingleBroadcastBytes =>
      config.tickHz > 0 ? 16 * 1024 : wasmMaxMessageBytes;

  final _serial = Serial();
  final _connectedSlots = <int>{};
  WorldSink? _sink;

  final _events = <_QueuedEvent>[];

  var _wasmTick = 0;
  var _lastNowMs = 0;
  var _tickAccum = 0.0;
  int? _scheduledWakeAtMs;
  Timer? _wakeTimer;
  bool _wakeDue = false;
  var _stepInFlight = false;
  var _microtaskScheduled = false;
  var _closed = false;
  Future<void>? _closing;

  // 1-second sliding window for outbound broadcast bandwidth budgets.
  int _bwWindowSec = 0;
  int _bwWasmBytes = 0;
  int _bwFanoutBytes = 0;

  @override
  int get capacity => config.capacity;

  @override
  int tick = 0;

  @override
  double elapsed = 0;

  static int Function() _startMonotonicClock() {
    final watch = Stopwatch()..start();
    return () => watch.elapsedMicroseconds;
  }

  int _nextNowMs() {
    final nowMs = _nowEpochMs();
    if (nowMs > _lastNowMs) _lastNowMs = nowMs;
    return _lastNowMs;
  }

  @override
  void attachSink(WorldSink sink) {
    _sink = sink;
  }

  @override
  void onJoin(int slot, String peerId) {
    if (_closed) return;
    final receivedUs = _nowMonotonicUs();
    final bytes = utf8.encode(peerId);
    if (wasmEventStride(bytes.length) > maxBatchBytes) {
      _handleFatal();
      return;
    }
    _connectedSlots.add(slot);
    _enqueue(wasmTagJoin, slot, receivedUs, bytes);
  }

  @override
  void onReconnect(int slot) {
    if (_closed) return;
    _connectedSlots.add(slot);
    _enqueue(wasmTagReconnect, slot, _nowMonotonicUs(), Uint8List(0));
  }

  @override
  void onDisconnect(int slot) {
    _connectedSlots.remove(slot);
  }

  @override
  void onLeave(int slot) {
    _connectedSlots.remove(slot);
    if (_closed) return;
    _enqueue(wasmTagLeave, slot, _nowMonotonicUs(), Uint8List(0));
  }

  @override
  void onInput(int slot, Uint8List bytes) {
    if (_closed || bytes.length > _maxInputBytes) return;
    _enqueue(wasmTagInput, slot, _nowMonotonicUs(), bytes);
  }

  void _updateWake(int wakeAtMs) {
    if (_closed || config.tickHz != 0) return;
    _wakeTimer?.cancel();
    _wakeTimer = null;
    _wakeDue = false;
    if (wakeAtMs <= 0) {
      _scheduledWakeAtMs = null;
      return;
    }
    _scheduledWakeAtMs = wakeAtMs;
    _scheduleNextWakeChunk();
  }

  void _scheduleNextWakeChunk() {
    final target = _scheduledWakeAtMs;
    if (_closed || config.tickHz != 0 || target == null) return;
    final delay = (target - _nextNowMs()).clamp(10, 3600000);
    _wakeTimer = Timer(Duration(milliseconds: delay), () {
      _wakeTimer = null;
      if (_closed || _scheduledWakeAtMs != target) return;
      if (_nextNowMs() < target) {
        _scheduleNextWakeChunk();
        return;
      }
      _scheduledWakeAtMs = null;
      _wakeDue = true;
      _maybeScheduleEventDrivenFlush();
    });
  }

  void _enqueue(int tag, int slot, int receivedUs, Uint8List payload) {
    bool isSlotInput(_QueuedEvent event) =>
        event.tag == wasmTagInput && event.slot == slot;
    if (tag == wasmTagInput) {
      var pending = 0;
      var oldest = -1;
      for (var i = 0; i < _events.length; i++) {
        if (!isSlotInput(_events[i])) continue;
        if (oldest == -1) oldest = i;
        if (++pending == maxInputsPerPlayerPerStep) {
          _events.removeAt(oldest);
          break;
        }
      }
    } else if (tag == wasmTagJoin || tag == wasmTagLeave) {
      _events.removeWhere(isSlotInput);
    }
    _events.add((
      tag: tag,
      slot: slot,
      receivedUs: receivedUs,
      payload: payload,
    ));
    _maybeScheduleEventDrivenFlush();
  }

  void _maybeScheduleEventDrivenFlush() {
    if (_closed || config.tickHz != 0) return;
    if (_stepInFlight || _microtaskScheduled) return;
    _microtaskScheduled = true;
    scheduleMicrotask(() {
      _microtaskScheduled = false;
      if (!_closed && !_stepInFlight && (_events.isNotEmpty || _wakeDue)) {
        _flushBatch();
      }
    });
  }

  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
    if (_closed || config.tickHz <= 0) return;
    if (_connectedSlots.isEmpty && _events.isEmpty) return;
    _tickAccum += seconds;
    final period = 1 / config.tickHz;
    if (_tickAccum < period || _stepInFlight) return;
    _tickAccum %= period;
    _flushBatch();
  }

  /// Leaves any events beyond the batch limit queued for the next step.
  Uint8List _drainBatch(int stepUs) {
    var totalBytes = 0;
    var count = 0;
    for (final event in _events) {
      final stride = wasmEventStride(event.payload.length);
      if (totalBytes + stride > maxBatchBytes) break;
      totalBytes += stride;
      count++;
    }

    final out = Uint8List(totalBytes);
    final view = ByteData.sublistView(out);
    var offset = 0;
    for (var i = 0; i < count; i++) {
      final rec = _events[i];
      writeWasmEventHeader(view, (
        tag: rec.tag,
        slot: rec.slot,
        length: rec.payload.length,
        ageUs: (stepUs - rec.receivedUs).clamp(0, 0xffffffff),
      ), offset);
      if (rec.payload.isNotEmpty) {
        final payloadStart = offset + wasmEventHeaderSize;
        out.setRange(
          payloadStart,
          payloadStart + rec.payload.length,
          rec.payload,
        );
      }
      offset += wasmEventStride(rec.payload.length);
    }
    _events.removeRange(0, count);
    return out;
  }

  void _flushBatch() {
    if (_closed || _stepInFlight) return;
    _stepInFlight = true;
    _wakeDue = false;
    final nowMs = _nextNowMs();
    final batch = _drainBatch(_nowMonotonicUs());
    unawaited(
      _serial.run(() async {
        if (_closed) return;
        try {
          _wasmTick++;
          final result = await host.step(
            instanceId: instanceId,
            tick: _wasmTick,
            nowMs: nowMs,
            events: batch,
          );
          await _handleStepResult(result);
        } on WasmFailure {
          _handleFatal();
        } finally {
          _stepInFlight = false;
          if (!_closed &&
              config.tickHz == 0 &&
              (_events.isNotEmpty || _wakeDue)) {
            _maybeScheduleEventDrivenFlush();
          }
        }
      }),
    );
  }

  @override
  void dispose() {
    unawaited(closeHostInstance());
  }

  Future<void> closeHostInstance() {
    if (_closing != null) return _closing!;
    _closed = true;
    _wakeTimer?.cancel();
    _wakeTimer = null;
    _scheduledWakeAtMs = null;
    _wakeDue = false;
    _events.clear();
    return _closing = _serial.run(() async {
      try {
        final closeResult = await host.closeInstance(
          instanceId,
          nowMs: _nextNowMs(),
        );
        await _handleStepResult(closeResult, flush: true);
        if ((closeResult.flags &
                    (wasmFlagWriteRecords | wasmFlagCheckpointBytes)) ==
                0 &&
            persistence != null &&
            config.scope != null) {
          await persistence!.writeRecords(
            config.scope!,
            worldKey,
            const [],
            flush: true,
          );
        }
      } catch (_) {
        // Best-effort flush before releasing the host.
      } finally {
        await pool?.release(host);
      }
    });
  }

  bool _allowOutboundBroadcast(int byteLen, SlotMask targets) {
    if (byteLen > _maxSingleBroadcastBytes) return false;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (nowSec != _bwWindowSec) {
      _bwWindowSec = nowSec;
      _bwWasmBytes = 0;
      _bwFanoutBytes = 0;
    }
    var recipients = 0;
    for (final slot in _connectedSlots) {
      if (targets.contains(slot)) recipients++;
    }
    final fanout = byteLen * (recipients < 1 ? 1 : recipients);
    if (_bwWasmBytes + byteLen > maxBroadcastBytesPerSecond ||
        _bwFanoutBytes + fanout > maxFanoutBytesPerSecond) {
      return false;
    }
    _bwWasmBytes += byteLen;
    _bwFanoutBytes += fanout;
    return true;
  }

  void _deliverBatch(Uint8List bytes, WorldSink sink) {
    final view = ByteData.sublistView(bytes);
    var offset = 0;
    while (offset + wasmEnvelopeHeaderSize <= bytes.length) {
      final header = readWasmEnvelopeHeader(view, offset);
      final len = header.length;
      final payloadStart = offset + wasmEnvelopeHeaderSize;
      final payloadEnd = payloadStart + len;
      if (payloadEnd > bytes.length) break;
      final targets = SlotMask(header.targetsLo, header.targetsHi);
      if (!targets.isEmpty && _allowOutboundBroadcast(len, targets)) {
        sink.send(
          Uint8List.sublistView(bytes, payloadStart, payloadEnd),
          targets: targets,
        );
      }
      offset += wasmEnvelopeStride(len);
    }
  }

  Future<void> _startHttp(Uint8List output) async {
    // Treat even the sandboxed native process as an untrusted IPC peer.
    // Only the parent has the immutable list that maps indices to grants.
    late final Map request;
    try {
      final value = jsonDecode(utf8.decode(output));
      if (http == null ||
          value is! Map ||
          value.keys.any((key) => !{'id', 'rule', 'body'}.contains(key))) {
        throw const FormatException();
      }
      final id = value['id'], rule = value['rule'], body = value['body'];
      if (id is! int ||
          id < 0 ||
          id > 0xffffffff ||
          rule is! int ||
          rule < 0 ||
          rule >= 32 ||
          (body != null &&
              (body is! String || utf8.encode(body).length > 8192))) {
        throw const FormatException();
      }
      request = value;
    } on FormatException {
      throw WasmFailure('Invalid HTTP request from host.');
    }
    // A worker may emit another request on every completion, including busy
    // and error results. Bound this loop before making an internal RPC.
    final minute = _nextNowMs() ~/ 60000;
    if (minute != _httpMinute) {
      _httpMinute = minute;
      _httpAttempts = 0;
    }
    if (++_httpAttempts > 60) {
      // Wait inside the serialized step so a retry loop cannot accumulate
      // timers. Players can stay connected through a quota overrun.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      _httpResult(request['id'], {'error': 'rate_limited'});
      return;
    }
    unawaited(_dispatchHttp(request));
  }

  Future<void> _dispatchHttp(Map request) async {
    Json response;
    if (_pendingHttp >= 2) {
      response = {'error': 'busy'};
    } else {
      _pendingHttp++;
      try {
        final reply = await http!(
          request['rule'] as int,
          request['body'] as String?,
        );
        final status = reply['status'], body = reply['body'];
        if (status is! int ||
            status < 100 ||
            status > 599 ||
            body is! String ||
            body.length > 10924 ||
            base64Decode(body).length > 8192) {
          throw const FormatException('Invalid authority reply');
        }
        response = {'status': status, 'body': body};
      } catch (_) {
        response = {'error': 'request_failed'};
      } finally {
        _pendingHttp--;
      }
    }
    _httpResult(request['id'], response);
  }

  void _httpResult(int id, Json response) {
    if (!_closed) {
      final bytes = utf8.encode(jsonEncode({'id': id, ...response}));
      if (bytes.length <= wasmMaxWorldEventBytes - wasmEventHeaderSize) {
        _enqueue(wasmTagHttpResult, 0, _nowMonotonicUs(), bytes);
      }
    }
  }

  Future<void> _handleStepResult(
    WasmStepResult result, {
    bool flush = false,
  }) async {
    if (!flush && !_closed && (result.flags & wasmFlagHttpRequest) != 0) {
      await _startHttp(result.output);
    }
    final sink = _sink;
    if (sink != null) {
      if ((result.flags & wasmFlagSend) != 0) {
        if (!result.targets.isEmpty &&
            _allowOutboundBroadcast(result.output.length, result.targets)) {
          sink.send(result.output, targets: result.targets);
        }
      } else if ((result.flags & wasmFlagSendBatch) != 0) {
        _deliverBatch(result.output, sink);
      }

      if (!result.kicks.isEmpty) {
        for (var slot = 1; slot <= capacity; slot++) {
          if (result.kicks.contains(slot)) {
            sink.kick(slot);
          }
        }
      }
    }

    if (!flush && (result.flags & wasmFlagWake) != 0) {
      _updateWake(result.wakeAtMs);
    }

    final store = persistence;
    final scope = config.scope;
    if ((result.flags & wasmFlagCheckpointBytes) != 0 &&
        result.records.isNotEmpty &&
        store != null &&
        scope != null) {
      try {
        await store.saveCheckpoint(
          scope,
          worldKey,
          result.records,
          isBinary: true,
          flush: flush,
        );
      } catch (error) {
        stderr.writeln(
          'worker-runtime: binary checkpoint write failed for $worldKey: $error',
        );
      }
    } else if ((result.flags & wasmFlagWriteRecords) != 0 &&
        result.records.isNotEmpty &&
        store != null &&
        scope != null) {
      try {
        final decoded = jsonDecode(utf8.decode(result.records));
        if (decoded is List) {
          final writes = [
            for (final item in decoded)
              if (item is Map) Map<String, dynamic>.from(item),
          ];
          if (writes.isNotEmpty) {
            await store.writeRecords(scope, worldKey, writes, flush: flush);
          }
        }
      } catch (error) {
        stderr.writeln(
          'worker-runtime: authority record write failed for $worldKey: $error',
        );
      }
    }
  }

  void _handleFatal() {
    if (_closed) return;
    _closed = true;
    onFatalError?.call(worldKey);
  }
}
