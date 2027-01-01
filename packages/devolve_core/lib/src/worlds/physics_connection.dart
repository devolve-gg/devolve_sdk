part of '../facade/devolve_facade.dart';

/// Server-computed 3D rigid body pose (world-space [Vec3] position + [Quat]
/// orientation).
final class PhysicsBodyPose {
  const PhysicsBodyPose({
    required this.position,
    required this.rotation,
  });

  final Vec3 position;
  final Quat rotation;

  double get x => position.x;
  double get y => position.y;
  double get z => position.z;
  double get qx => rotation.x;
  double get qy => rotation.y;
  double get qz => rotation.z;
  double get qw => rotation.w;

  Map<String, Object> toJson() => {
    'position': position.toJson(),
    'rotation': rotation.toJson(),
  };

  /// Linearly interpolates position and normalized shortest-arc quaternion.
  static PhysicsBodyPose lerp(PhysicsBodyPose a, PhysicsBodyPose b, double t) {
    final u = t.clamp(0.0, 1.0);
    return PhysicsBodyPose(
      position: Vec3(
        a.x + (b.x - a.x) * u,
        a.y + (b.y - a.y) * u,
        a.z + (b.z - a.z) * u,
      ),
      rotation: Quat.slerp(a.rotation, b.rotation, u),
    );
  }
}

/// Newly started collision or trigger overlap reported by the physics server.
final class PhysicsCollisionEvent {
  const PhysicsCollisionEvent({
    required this.bodyA,
    required this.bodyB,
    required this.kind,
  });

  final String bodyA;
  final String bodyB;
  final CollisionKind kind;

  bool get isTrigger => kind == CollisionKind.trigger;
  bool involves(String id) => bodyA == id || bodyB == id;

  Map<String, Object> toJson() => {
    'bodyA': bodyA,
    'bodyB': bodyB,
    'kind': kind.wireValue,
    'isTrigger': isTrigger,
  };
}

/// One authoritative 20 Hz physics snapshot emitted by `PhysicsWorldModule`.
final class PhysicsSnapshot {
  const PhysicsSnapshot({
    required this.tick,
    required this.serverTimeMs,
    required this.participants,
    this.scene,
    this.bodies = const {},
    this.collisions = const [],
  });

  final int tick;
  final int serverTimeMs;
  final List<String> participants;
  final PhysicsSceneSource? scene;
  final Map<String, PhysicsBodyPose> bodies;
  final List<PhysicsCollisionEvent> collisions;
}

/// A live connection to a World's managed 20 Hz 3D rigid-body physics service
/// (`/physics/<ownerDid>/<rkey>`, backed by `ReactPhysics3D`).
///
/// Static geometry, rules, and prefabs are loaded into memory from a verified
/// `.dphys` [PhysicsSceneSource] via [loadScene] (with zero Wasm workers).
/// Connected clients spawn dynamic player bodies (`addBody`, `spawnPrefab`),
/// apply continuous movement forces (`setForce`, `clearForce`), apply impulses
/// (`applyImpulse`), and interpolate poses (`sampleBodies`).
final class PhysicsWorldConnection {
  PhysicsWorldConnection._(this.world, this.user, this._client) {
    _sub = _client.messages.listen(_receive);
    _client.onEvent = (event) {
      if (event['kind'] == 'closed') {
        unawaited(leave());
      }
    };
  }

  final World world;
  final AuthenticatedUser user;
  final WorldClient _client;
  late final StreamSubscription<Uint8List> _sub;

  final _ready = Completer<void>();
  int _nextReqId = 0;
  final Map<int, Completer<void>> _pendingAcks = <int, Completer<void>>{};

  final _snapshots = StreamController<PhysicsSnapshot>.broadcast();
  final _scenes = StreamController<PhysicsSceneSource>.broadcast();
  final _collisions = StreamController<PhysicsCollisionEvent>.broadcast();
  final _joins = StreamController<String>.broadcast();
  final _leaves = StreamController<String>.broadcast();
  final _clock = Stopwatch()..start();

  PhysicsSnapshot? _previous;
  PhysicsSnapshot? _latest;
  int _lastSceneRevision = 0;
  PhysicsSceneSource? _lastObservedScene;
  int _latestReceivedUs = 0;
  int _intervalUs = 50000; // 20 Hz (50 ms)
  Future<void>? _closing;

  bool get connected => _client.connected && !closed;
  bool get closed => _closing != null;
  PhysicsSnapshot? get latestSnapshot => _latest;

  /// Verified DIDs of all currently connected participants in join order.
  List<String> get participants => _latest?.participants ?? const <String>[];

  /// Active `.dphys` scene currently loaded in the live physics room, if any.
  PhysicsSceneSource? get scene => _latest?.scene;

  Stream<PhysicsSnapshot> get onSnapshot => _snapshots.stream;

  /// Emits the active `.dphys` scene immediately if one is already loaded in
  /// the room, and emits again whenever any connected player switches to a new
  /// scene (or reloads with `reload: true`) via [loadScene].
  Stream<PhysicsSceneSource> get onScene =>
      Stream<PhysicsSceneSource>.multi((controller) {
        final current = scene;
        if (current != null && !closed) {
          controller.add(current);
        }
        if (closed) {
          unawaited(controller.close());
          return;
        }
        final sub = _scenes.stream.listen(
          controller.add,
          onError: controller.addError,
          onDone: controller.close,
        );
        controller.onCancel = sub.cancel;
      });

  Stream<PhysicsCollisionEvent> get onCollision => _collisions.stream;
  Stream<String> get onJoin => _joins.stream;
  Stream<String> get onLeave => _leaves.stream;

  void _sendCommand(Map<String, Object?> payload) {
    if (!connected) throw StateError('Physics world connection is unavailable');
    _client.sendBytes(Uint8List.fromList(utf8.encode(jsonEncode(payload))));
  }

  Future<void> _sendSceneRequest(
    String cmd,
    PhysicsSceneSource source, {
    bool reload = false,
  }) {
    if (!connected) {
      return Future<void>.error(
        StateError('Physics world connection is unavailable'),
      );
    }
    final req = ++_nextReqId;
    final completer = Completer<void>();
    _pendingAcks[req] = completer;
    try {
      _sendCommand({
        'cmd': cmd,
        'req': req,
        'scene': source.toJson(),
        if (reload) 'reload': true,
      });
    } catch (error, stackTrace) {
      _pendingAcks.remove(req);
      completer.completeError(error, stackTrace);
    }
    return completer.future;
  }

  Future<void> _initialize() => _ready.future;

  // ---- Dynamic rigid bodies & physics primitives ---------------------------

  /// Spawns or replaces this player's custom dynamic rigid body (enforced by
  /// the scene's `CustomBodyRules`: `maxPerPlayer`, extent bounds, mass bounds,
  /// `maxSpeed`, `maxForce`, and `maxImpulse`).
  Future<void> addBody({
    required String id,
    required PhysicsBodyShape shape,
    required Vec3 position,
    Quat? rotation,
    double mass = 1.0,
    double restitution = 0.3,
    double friction = 0.5,
    bool lockRotation = false,
    double? maxSpeed,
    double? maxForce,
    double? maxImpulse,
    Vec3? velocity,
    Vec3? impulse,
  }) async {
    _sendCommand({
      'cmd': 'addBody',
      'id': id,
      'shape': shape.toWire(),
      'position': position.toJson(),
      if (rotation != null) 'rotation': rotation.normalized().toJson(),
      'mass': mass,
      'restitution': restitution,
      'friction': friction,
      if (lockRotation) 'lockRotation': true,
      'maxSpeed': ?maxSpeed,
      'maxForce': ?maxForce,
      'maxImpulse': ?maxImpulse,
      if (velocity != null) 'velocity': velocity.toJson(),
      if (impulse != null) 'impulse': impulse.toJson(),
    });
  }

  /// Spawns a pre-declared rigid body template from `PhysicsScene.prefabs`
  /// (enforcing the prefab's exact shape, motion, limits, and `maxPerPlayer`).
  Future<void> spawnPrefab(
    String prefab, {
    required String id,
    required Vec3 position,
    Quat? rotation,
    Vec3? velocity,
    Vec3? impulse,
  }) async {
    _sendCommand({
      'cmd': 'spawnPrefab',
      'prefab': prefab,
      'id': id,
      'position': position.toJson(),
      if (rotation != null) 'rotation': rotation.normalized().toJson(),
      if (velocity != null) 'velocity': velocity.toJson(),
      if (impulse != null) 'impulse': impulse.toJson(),
    });
  }

  /// Applies a continuous world-space force (Newtons) to body [id] on every
  /// server simulation step until changed or cleared via [clearForce].
  /// Self-propulsion along the force direction stops accelerating above
  /// `maxSpeed`, without clamping higher external collision or gravity speeds.
  Future<void> setForce(String id, Vec3 force) async {
    _sendCommand({
      'cmd': 'setForce',
      'id': id,
      'force': force.toJson(),
    });
  }

  /// Clears any held [setForce] on body [id] so friction and collisions let it
  /// slow or bounce naturally.
  Future<void> clearForce(String id) async {
    _sendCommand({'cmd': 'clearForce', 'id': id});
  }

  /// Applies an instantaneous world-space impulse to dynamic body [id] (clamped
  /// to `maxImpulse` server-side).
  Future<void> applyImpulse(String id, Vec3 impulse) async {
    _sendCommand({
      'cmd': 'applyImpulse',
      'id': id,
      'impulse': impulse.toJson(),
    });
  }

  /// Removes a dynamic rigid body by [id].
  Future<void> removeBody(String id) async {
    _sendCommand({'cmd': 'removeBody', 'id': id});
  }

  /// Synchronizes the active `.dphys` scene in memory on the physics server.
  ///
  /// If [scene] is already the active scene in this World and [reload] is
  /// `false` (the default), the server treats the call as a no-op so every
  /// client can safely call [loadScene] on startup or map transitions without
  /// resetting a running simulation. Pass `reload: true` to force resetting
  /// the current scene's Baked Objects and clearing Runtime Objects.
  Future<void> loadScene(PhysicsSceneSource scene, {bool reload = false}) =>
      _sendSceneRequest('loadScene', scene, reload: reload);

  // ---- Per-frame interpolation ---------------------------------------------

  double _alpha(int? elapsedMicros) {
    if (_previous == null || _intervalUs <= 0) return 1.0;
    final nowUs = elapsedMicros ?? _clock.elapsedMicroseconds;
    return ((nowUs - _latestReceivedUs) / _intervalUs).clamp(0.0, 1.0);
  }

  /// Returns smoothly interpolated dynamic rigid body poses between the two
  /// most recent 20 Hz server snapshots for 60+ fps rendering.
  Map<String, PhysicsBodyPose> sampleBodies({int? elapsedMicros}) {
    final latest = _latest;
    if (latest == null || latest.bodies.isEmpty) return const {};
    final prev = _previous;
    if (prev == null || _intervalUs <= 0) {
      return latest.bodies;
    }
    final t = _alpha(elapsedMicros);
    final result = <String, PhysicsBodyPose>{};
    for (final entry in latest.bodies.entries) {
      final before = prev.bodies[entry.key];
      result[entry.key] = before == null
          ? entry.value
          : PhysicsBodyPose.lerp(before, entry.value, t);
    }
    return Map.unmodifiable(result);
  }

  void _receive(Uint8List frame) {
    if (closed || frame.isEmpty || frame.first != 0x7b) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(frame));
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    if (decoded.containsKey('ack')) {
      final ack = decoded['ack'];
      if (ack is int) {
        final completer = _pendingAcks.remove(ack);
        if (completer != null && !completer.isCompleted) {
          final err = decoded['err'];
          if (err is String && err.isNotEmpty) {
            final msg = decoded['msg'];
            completer.completeError(
              StateError(msg is String && msg.isNotEmpty ? '$err: $msg' : err),
            );
          } else {
            completer.complete();
          }
        }
      }
      return;
    }

    final tick = decoded['t'];
    final at = decoded['at'];
    final rawParticipants = decoded['p'];
    if (tick is! int || at is! int || rawParticipants is! List) {
      return;
    }

    final parsedScene = PhysicsSceneSource.tryFromJson(decoded['s']);
    final rawSceneRevision = decoded['sr'];
    final sr = rawSceneRevision is int ? rawSceneRevision : null;
    final sceneChanged =
        parsedScene != null &&
        ((sr != null && sr != _lastSceneRevision) ||
            (sr == null && parsedScene != _lastObservedScene));
    if (sceneChanged) {
      if (sr != null) _lastSceneRevision = sr;
      _lastObservedScene = parsedScene;
    }

    final seen = <String>{};
    final participants = <String>[
      for (final item in rawParticipants)
        if (item is String && item.startsWith('did:') && seen.add(item)) item,
    ];

    final bodies = <String, PhysicsBodyPose>{};
    final rawBodies = decoded['b'];
    if (rawBodies is Map<String, dynamic>) {
      for (final entry in rawBodies.entries) {
        final vals = entry.value;
        if (vals is! List || vals.length < 7) continue;
        final x = vals[0], y = vals[1], z = vals[2];
        final qx = vals[3], qy = vals[4], qz = vals[5], qw = vals[6];
        if (x is! num ||
            y is! num ||
            z is! num ||
            qx is! num ||
            qy is! num ||
            qz is! num ||
            qw is! num) {
          continue;
        }
        bodies[entry.key] = PhysicsBodyPose(
          position: Vec3(x.toDouble(), y.toDouble(), z.toDouble()),
          rotation: Quat(
            qx.toDouble(),
            qy.toDouble(),
            qz.toDouble(),
            qw.toDouble(),
          ),
        );
      }
    }

    final collisions = <PhysicsCollisionEvent>[];
    final rawCollisions = decoded['c'];
    if (rawCollisions is List) {
      for (final item in rawCollisions) {
        if (item is! List || item.length < 3) continue;
        final a = item[0], b = item[1], trig = item[2];
        if (a is! String || b is! String) continue;
        collisions.add(
          PhysicsCollisionEvent(
            bodyA: a,
            bodyB: b,
            kind: (trig == 1 || trig == true || trig == CollisionKind.trigger.wireValue)
                ? CollisionKind.trigger
                : CollisionKind.contact,
          ),
        );
      }
    }

    final prev = _latest;
    final snapshot = PhysicsSnapshot(
      tick: tick,
      serverTimeMs: at,
      participants: List.unmodifiable(participants),
      scene: parsedScene,
      bodies: Map.unmodifiable(bodies),
      collisions: List.unmodifiable(collisions),
    );
    final nowUs = _clock.elapsedMicroseconds;
    if (prev != null) {
      final serverDeltaUs = (at - prev.serverTimeMs) * 1000;
      if (serverDeltaUs > 0 && serverDeltaUs <= 1000000) {
        _intervalUs = serverDeltaUs;
      }
    }
    _previous = sceneChanged ? null : prev;
    _latest = snapshot;
    _latestReceivedUs = nowUs;

    final prevSet = prev?.participants.toSet() ?? const <String>{};
    final nextSet = participants.toSet();
    for (final departed in prevSet) {
      if (!nextSet.contains(departed)) _leaves.add(departed);
    }
    for (final joined in participants) {
      if (!prevSet.contains(joined)) _joins.add(joined);
    }
    for (final event in collisions) {
      _collisions.add(event);
    }
    if (sceneChanged) {
      _scenes.add(parsedScene);
    }
    _snapshots.add(snapshot);
    if (!_ready.isCompleted) {
      _ready.complete();
    }
  }

  Future<void> leave() => _closing ??= _close();

  Future<void> _close() async {
    _client.onEvent = null;
    if (!_ready.isCompleted) {
      _ready.completeError(StateError('Physics world connection closed'));
    }
    for (final completer in _pendingAcks.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('Physics world connection closed'));
      }
    }
    _pendingAcks.clear();
    await _sub.cancel();
    unawaited(_scenes.close());
    unawaited(_snapshots.close());
    unawaited(_collisions.close());
    unawaited(_joins.close());
    unawaited(_leaves.close());
    await _client.close();
  }
}
