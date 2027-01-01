import 'dart:async';
import 'dart:math';

import '../engine.dart';

/// Supervisor failures carrying an error code for HTTP/edge responses.
class WorldException implements Exception {
  const WorldException(this.code, this.message);
  final String code;
  final String message;

  @override
  String toString() => 'WorldException($code): $message';
}

/// Optional admission constraints supplied by a verified release.
abstract interface class WorldAdmission {
  bool admits(String? identity, bool? guest);
}

/// Constructed world returned by a [WorldBuilder].
typedef BuiltWorld = ({
  WorldInstance instance,
  bool destroyOnIdle,
  Future<void> Function()? onDispose,
});

/// Single world builder callback replacing multi-template factories.
typedef WorldBuilder = FutureOr<BuiltWorld> Function(
  String worldKey,
  Map<String, dynamic> config,
);

/// Pass verified claims separately from the untrusted world record. Builders
/// that enforce a release policy can reject a cold join before starting code.
typedef WorldCaller = ({String? identity, bool? guest});
typedef CallerAwareWorldBuilder = FutureOr<BuiltWorld> Function(
  String worldKey,
  Map<String, dynamic> config, {
  WorldCaller? caller,
});

/// A live world registration: the built instance plus lifecycle bookkeeping.
class SupervisedWorld {
  SupervisedWorld({
    required this.key,
    required this.built,
    required this.createdAtSeconds,
    this.game,
    this.worldId,
    this.destroyOnIdle,
    this.expiresAt,
  });

  final String key;

  /// The World's canonical identity: `<hostDid>/<rkey>`. [key] is the
  /// supervisor's session key, which also carries the service route for
  /// non-default routes; analytics attributes observations to this.
  final String? worldId;
  final String? game;
  final BuiltWorld built;
  final bool? destroyOnIdle;
  final DateTime? expiresAt;
  final double createdAtSeconds;

  bool get shouldDestroyOnIdle => destroyOnIdle ?? built.destroyOnIdle;
  bool running = true;
  bool everHadPeer = false;
  double? idleSinceSeconds;

  WorldInstance get instance => built.instance;
  int get peerCount => instance.peerCount;
  int get connectedPeerCount => instance.connectedPeerCount;
  int get capacity => instance.module.capacity;
  bool get reaped => !running;

  bool admits(String? identity, bool? guest) {
    final policy = instance.module;
    if (policy case WorldAdmission admission) {
      return admission.admits(identity, guest);
    }
    return true;
  }
}

/// Per-world metrics snapshot.
class WorldMetrics {
  const WorldMetrics({
    required this.key,
    required this.peers,
    required this.capacity,
    required this.tick,
    required this.reaped,
  });

  final String key;
  final int peers;
  final int capacity;
  final int tick;
  final bool reaped;
}

/// Multi-world registry, capacity gate, master ticker, and idle reaper.
class WorldSupervisor {
  WorldSupervisor({
    required this.worldBuilder,
    this.maxWorlds = 256,
    this.maxReservedCapacity = 4096,
    this.idleTtl = const Duration(minutes: 5),
    this.unjoinedTtl = const Duration(seconds: 20),
  });

  final WorldBuilder worldBuilder;
  final int maxWorlds;
  final int maxReservedCapacity;
  final Duration idleTtl;
  final Duration unjoinedTtl;

  final _worlds = <String, SupervisedWorld>{};
  final _watch = Stopwatch()..start();
  Timer? _ticker;
  double _lastPumpSeconds = 0;
  double _clock = 0;
  double _sinceReapCheck = 0;

  Iterable<SupervisedWorld> get worlds =>
      _worlds.values.where((world) => !world.instance.closed);

  int get totalPeers =>
      _worlds.values.fold(0, (sum, world) => sum + world.peerCount);

  int get reservedCapacity =>
      worlds.fold(0, (sum, world) => sum + world.capacity);

  List<WorldMetrics> metrics() => [
    for (final world in worlds)
      WorldMetrics(
        key: world.key,
        peers: world.peerCount,
        capacity: world.capacity,
        tick: world.instance.tick,
        reaped: world.reaped,
      ),
  ];

  double get clockSeconds => _clock;

  SupervisedWorld? world(String worldKey) {
    final world = _worlds[worldKey];
    if (world == null || world.instance.closed) return null;
    return world;
  }

  /// Optional observer called once per registered World, before any peer can
  /// attach. Used by the runtime analytics sampler to install its peer
  /// observer and carry first-seen observations between samples.
  void Function(SupervisedWorld world)? onWorldAdded;

  Future<SupervisedWorld> createWorldAsync({
    required Map<String, dynamic> config,
    WorldCaller? caller,
    String? worldKey,
    String? game,
    String? worldId,
    bool? destroyOnIdle,
    DateTime? expiresAt,
  }) async {
    if (worlds.length >= maxWorlds ||
        reservedCapacity >= maxReservedCapacity) {
      throw const WorldException('quota_exceeded', 'node world limits reached');
    }
    final key = worldKey ?? _token(24);
    final builder = worldBuilder;
    final built = builder is CallerAwareWorldBuilder
        ? await builder(key, config, caller: caller)
        : await builder(key, config);
    return _registerBuilt(
      key: key,
      built: built,
      game: game,
      worldId: worldId,
      destroyOnIdle: destroyOnIdle,
      expiresAt: expiresAt,
    );
  }

  SupervisedWorld _registerBuilt({
    required String key,
    required BuiltWorld built,
    String? game,
    String? worldId,
    bool? destroyOnIdle,
    DateTime? expiresAt,
  }) {
    final capacity = built.instance.module.capacity;
    if (worlds.length >= maxWorlds ||
        reservedCapacity + capacity > maxReservedCapacity) {
      unawaited(built.instance.close());
      if (built.onDispose != null) unawaited(built.onDispose!());
      throw const WorldException(
        'quota_exceeded',
        'node capacity limits reached',
      );
    }
    final world = SupervisedWorld(
      key: key,
      built: built,
      createdAtSeconds: _clock,
      game: game,
      worldId: worldId,
      destroyOnIdle: destroyOnIdle,
      expiresAt: expiresAt,
    );
    if (_worlds.containsKey(world.key)) {
      unawaited(built.instance.close());
      if (built.onDispose != null) unawaited(built.onDispose!());
      throw const WorldException('invalid_request', 'world key already in use');
    }
    world.idleSinceSeconds = _clock;
    _worlds[world.key] = world;
    onWorldAdded?.call(world);
    return world;
  }

  Future<WorldPeer?> attach(
    String worldKey,
    GameConnection connection, {
    String? identity,
    bool? guest,
    String? session,
  }) {
    final world = this.world(worldKey);
    if (world == null) {
      throw WorldException('not_found', 'no world $worldKey');
    }
    if (!world.admits(identity, guest)) {
      unawaited(connection.close(1008, 'Caller denied'));
      return Future.value();
    }
    final wasReaped = world.reaped;
    return world.instance
        .runTransport(
          connection,
          identity: identity,
          session: session,
          onDisconnected: () => _peerLeft(world),
        )
        .then((peer) {
          if (peer != null) {
            world.everHadPeer = true;
            world.running = true;
            world.idleSinceSeconds = null;
          } else if (world.peerCount == 0 && wasReaped) {
            world.running = false;
          }
          return peer;
        });
  }

  void _peerLeft(SupervisedWorld world) {
    if (world.peerCount == 0) {
      world.idleSinceSeconds ??= _clock;
    }
  }

  Future<void> destroy(String worldKey) async {
    final world = _worlds.remove(worldKey);
    if (world == null) return;
    world.running = false;
    await world.instance.close();
    await world.built.onDispose?.call();
  }

  Future<void> close() async {
    stopTicker();
    final draining = [for (final world in _worlds.values) world.key];
    for (final key in draining) {
      await destroy(key);
    }
  }

  void startTicker({double hz = 60}) {
    if (_ticker != null) return;
    _lastPumpSeconds = _watch.elapsedMicroseconds / 1e6;
    _ticker = Timer.periodic(
      Duration(microseconds: (1000000 / hz).round()),
      (_) {
        final now = _watch.elapsedMicroseconds / 1e6;
        pumpSeconds(now - _lastPumpSeconds);
        _lastPumpSeconds = now;
      },
    );
  }

  void stopTicker() {
    _ticker?.cancel();
    _ticker = null;
    _lastPumpSeconds = _watch.elapsedMicroseconds / 1e6;
  }

  void pumpSeconds(double seconds) {
    if (!seconds.isFinite || seconds <= 0) return;
    _clock += seconds;
    var remaining = seconds;
    while (remaining > 0) {
      final slice = remaining > 0.05 ? 0.05 : remaining;
      for (final world in worlds.toList()) {
        if (!world.running) continue;
        try {
          world.instance.advance(slice);
        } catch (_) {
          unawaited(destroy(world.key));
        }
      }
      remaining -= slice;
    }
    _sinceReapCheck += seconds;
    if (_sinceReapCheck < 1) return;
    _sinceReapCheck = 0;
    final ttl = idleTtl.inMilliseconds / 1000;
    final unjoinedLimit = unjoinedTtl.inMilliseconds / 1000;
    final nowUtc = DateTime.now().toUtc();
    for (final world in worlds.toList()) {
      final exp = world.expiresAt;
      if (exp != null && !exp.isAfter(nowUtc)) {
        unawaited(destroy(world.key));
        continue;
      }
      if (!world.everHadPeer &&
          world.peerCount == 0 &&
          _clock - world.createdAtSeconds >= unjoinedLimit) {
        if (world.shouldDestroyOnIdle) {
          unawaited(destroy(world.key));
        } else {
          world.instance.stop();
          world.running = false;
        }
        continue;
      }
      final idleAt = world.idleSinceSeconds;
      if (world.running &&
          world.peerCount == 0 &&
          idleAt != null &&
          _clock - idleAt >= ttl) {
        if (world.shouldDestroyOnIdle) {
          unawaited(destroy(world.key));
        } else {
          world.instance.stop();
          world.running = false;
        }
      }
    }
  }

  static String _token(int length) {
    const alphabet = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789';
    final random = Random.secure();
    return String.fromCharCodes([
      for (var i = 0; i < length; i++)
        alphabet.codeUnitAt(random.nextInt(alphabet.length)),
    ]);
  }
}
