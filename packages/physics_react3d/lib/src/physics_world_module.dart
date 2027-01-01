import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:devolve_realtime/devolve_realtime.dart';

import 'kinematic_backend.dart';
import 'physics_backend.dart';

final class _PhysicsPeer {
  _PhysicsPeer({
    required this.slot,
    required this.did,
    required this.joinOrder,
  });

  final int slot;
  final String did;
  final int joinOrder;
  final Queue<double> inputTimestamps = Queue<double>();
}

final class _ManagedDynamicBody {
  _ManagedDynamicBody({
    required this.id,
    required this.control,
    this.spawnedByDid,
    this.prefabName,
    this.despawnOnLeaveDid,
    this.maxSpeed,
    this.maxForce,
    this.maxImpulse,
  });

  final String id;
  final BodyControl control;
  final String? spawnedByDid;
  final String? prefabName;
  final String? despawnOnLeaveDid;
  final double? maxSpeed;
  final double? maxForce;
  final double? maxImpulse;

  Vec3? drivenForce;

  bool get hasDrivenForce => drivenForce != null;

  void clearDrivenForce() {
    drivenForce = null;
  }
}

/// Managed 20 Hz 3D rigid-body physics [WorldModule] backed by `ReactPhysics3D`.
///
/// Seeds static colliders, triggers, terrain, prefabs, and player body rules
/// directly from a verified `.dphys` [PhysicsScene] loaded via `loadScene`
/// (or [initialScene] in tests, with zero Wasm worker processes).
class PhysicsWorldModule implements WorldModule, WorldAdmission {
  PhysicsWorldModule({
    this.capacity = 16,
    PhysicsBackend? backend,
    this.callers,
    this.scope,
    this.maxInputsPerSecond = 60,
    PhysicsScene? initialScene,
    PhysicsSceneSource? initialSceneSource,
    this.onLoadScene,
  }) : _backend = backend ?? KinematicBackend(groundY: 0),
       _activeSceneSource = initialSceneSource,
       _sceneRevision = initialSceneSource != null ? 1 : 0 {
    if (capacity < 1 || capacity > 64) {
      throw RangeError.range(capacity, 1, 64, 'capacity');
    }
    _backend.createWorld(
      gravityX: _gravity.x,
      gravityY: _gravity.y,
      gravityZ: _gravity.z,
    );
    applyScene(initialScene ?? defaultAdhocScene);
  }

  /// Named constructor retained for runtime wiring.
  PhysicsWorldModule.managed({
    int capacity = 16,
    PhysicsBackend? backend,
    Set<String>? callers,
    String? scope,
    int maxInputsPerSecond = 60,
    PhysicsScene? initialScene,
    PhysicsSceneSource? initialSceneSource,
    Future<PhysicsScene> Function(PhysicsSceneSource source)? onLoadScene,
  }) : this(
         capacity: capacity,
         backend: backend,
         callers: callers,
         scope: scope,
         maxInputsPerSecond: maxInputsPerSecond,
         initialScene: initialScene,
         initialSceneSource: initialSceneSource,
         onLoadScene: onLoadScene,
       );

  /// Default scene applied before any `.dphys` scene has been loaded.
  static const PhysicsScene defaultAdhocScene = PhysicsScene();

  /// Fixed managed simulation and snapshot frequency (20 Hz = 50 ms step).
  static const int defaultHz = 20;
  static const int maxStaticColliders = PhysicsScene.maxColliders;
  static const int maxDynamicBodies = PhysicsScene.maxBodies;
  static const int maxHeightfieldSide = PhysicsScene.maxHeightfieldSide;
  static const double hardMaxSpeed = 200.0;
  static const double hardMaxForce = 100000.0;
  static const double hardMaxImpulse = 10000.0;

  static final RegExp _idPattern = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');
  static const Set<String> _queuedDuringLoadCmds = <String>{
    'addBody',
    'spawnPrefab',
    'setForce',
    'clearForce',
    'applyImpulse',
    'removeBody',
  };

  final PhysicsBackend _backend;

  final Set<String>? callers;
  final String? scope;
  final int maxInputsPerSecond;
  final Future<PhysicsScene> Function(PhysicsSceneSource source)? onLoadScene;

  @override
  final int capacity;

  @override
  int tick = 0;

  @override
  double elapsed = 0;

  /// Count of dropped invalid, unauthorized, or over-rate packets.
  int rejectedInputs = 0;

  Vec3 _gravity = Vec3.earthGravity;
  CustomBodyRules _customBodies = CustomBodyRules.disabled;
  Map<String, PhysicsPrefab> _prefabs = const {};
  PhysicsSceneSource? _activeSceneSource;
  int _sceneRevision;
  bool _loadingScene = false;
  PhysicsSceneSource? _loadingSceneSource;
  final List<({int slot, int? req})> _awaitingLoadScene =
      <({int slot, int? req})>[];
  final Queue<(_PhysicsPeer, String, Map<String, dynamic>)>
  _pendingWhileLoading = Queue<(_PhysicsPeer, String, Map<String, dynamic>)>();

  Vec3 get gravity => _gravity;
  CustomBodyRules get customBodies => _customBodies;
  PhysicsSceneSource? get sceneSource => _activeSceneSource;
  int get sceneRevision => _sceneRevision;
  int get staticColliderCount => _staticColliderIds.length;
  int get kinematicBodyCount => _kinematicBodies.length;
  int get dynamicBodyCount => _dynamicBodies.length;

  int _nextJoinOrder = 0;
  double _sceneStartElapsed = 0;
  final Map<int, _PhysicsPeer> _peers = <int, _PhysicsPeer>{};
  final Set<String> _staticColliderIds = <String>{};
  final Map<String, PhysicsKinematic> _kinematicBodies =
      <String, PhysicsKinematic>{};
  final Map<String, _ManagedDynamicBody> _dynamicBodies =
      <String, _ManagedDynamicBody>{};
  WorldSink? _sink;
  bool _disposed = false;

  @override
  bool admits(String? identity, bool? guest) {
    final allowed = callers;
    if (allowed == null) return true;
    if (identity == null || scope == null) return false;
    if (allowed.contains(identity)) return true;
    if (allowed.contains('publisher') && identity == scope!.split('/')[1]) {
      return true;
    }
    if (guest == null) return allowed.containsAll(['player', 'guest']);
    return allowed.contains(guest ? 'guest' : 'player');
  }

  @override
  void attachSink(WorldSink sink) {
    _sink = sink;
  }

  @override
  void onJoin(int slot, String peerId) {
    if (_disposed || slot < 1 || slot > 64) return;
    _peers[slot] = _PhysicsPeer(
      slot: slot,
      did: peerId,
      joinOrder: ++_nextJoinOrder,
    );
    _sendSnapshot(SlotMask.all);
  }

  @override
  void onReconnect(int slot) {
    if (_disposed || !_peers.containsKey(slot)) return;
    _sendSnapshot(SlotMask.ofSlot(slot));
  }

  @override
  void onDisconnect(int slot) {
    final peer = _peers[slot];
    if (peer == null) return;
    final peerControl = BodyControl.player(peer.did);
    // Clear held forces on bodies controlled by a disconnected peer so they
    // stop accelerating and slow naturally under friction during grace window.
    for (final body in _dynamicBodies.values) {
      if (body.control == peerControl && body.hasDrivenForce) {
        body.clearDrivenForce();
      }
    }
  }

  @override
  void onLeave(int slot) {
    final peer = _peers.remove(slot);
    if (peer == null) return;
    final toRemove = <String>[
      for (final entry in _dynamicBodies.entries)
        if (entry.value.despawnOnLeaveDid == peer.did) entry.key,
    ];
    for (final id in toRemove) {
      _backend.removeDynamicBody(id);
      _dynamicBodies.remove(id);
    }
    final peerControl = BodyControl.player(peer.did);
    for (final body in _dynamicBodies.values) {
      if (body.control == peerControl) {
        body.clearDrivenForce();
      }
    }
    _sendSnapshot(SlotMask.all);
  }

  @override
  void onInput(int slot, Uint8List bytes) {
    if (_disposed || bytes.isEmpty) return;
    final peer = _peers[slot];
    if (peer == null) return;

    while (peer.inputTimestamps.isNotEmpty &&
        elapsed - peer.inputTimestamps.first > 1.0) {
      peer.inputTimestamps.removeFirst();
    }
    if (peer.inputTimestamps.length >= maxInputsPerSecond) {
      rejectedInputs++;
      return;
    }
    peer.inputTimestamps.addLast(elapsed);

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      rejectedInputs++;
      return;
    }
    if (decoded is! Map<String, dynamic>) {
      rejectedInputs++;
      return;
    }
    final cmd = decoded['cmd'];
    if (cmd is! String) {
      rejectedInputs++;
      return;
    }
    _handleCommand(peer, cmd, decoded);
  }

  /// Applies a validated [PhysicsScene] to this running physics world,
  /// preserving connected participants in `_peers`.
  void applyScene(PhysicsScene scene, {bool clearExisting = false}) {
    scene.validate();
    if (clearExisting) {
      _backend.clearScene();
      _staticColliderIds.clear();
      _kinematicBodies.clear();
      _dynamicBodies.clear();
    }
    _sceneStartElapsed = elapsed;
    _gravity = scene.gravity;
    _backend.setGravity(_gravity.x, _gravity.y, _gravity.z);
    _customBodies = scene.customBodies;
    _prefabs = Map<String, PhysicsPrefab>.unmodifiable(scene.prefabs);

    for (final collider in scene.colliders) {
      switch (collider) {
        case StaticBox(
          :final id,
          :final center,
          :final halfExtents,
          :final friction,
          :final restitution,
          :final isTrigger,
        ):
          _backend.addStaticBox(
            id,
            centerX: center.x,
            centerY: center.y,
            centerZ: center.z,
            halfX: halfExtents.x,
            halfY: halfExtents.y,
            halfZ: halfExtents.z,
            friction: friction,
            restitution: restitution,
            isTrigger: isTrigger,
          );
        case StaticSphere(
          :final id,
          :final center,
          :final radius,
          :final friction,
          :final restitution,
          :final isTrigger,
        ):
          _backend.addStaticSphere(
            id,
            centerX: center.x,
            centerY: center.y,
            centerZ: center.z,
            radius: radius,
            friction: friction,
            restitution: restitution,
            isTrigger: isTrigger,
          );
        case StaticCapsule(
          :final id,
          :final base,
          :final top,
          :final radius,
          :final friction,
          :final restitution,
          :final isTrigger,
        ):
          _backend.addStaticCapsule(
            id,
            baseX: base.x,
            baseY: base.y,
            baseZ: base.z,
            topX: top.x,
            topY: top.y,
            topZ: top.z,
            radius: radius,
            friction: friction,
            restitution: restitution,
            isTrigger: isTrigger,
          );
        case StaticTrimesh(
          :final id,
          :final vertices,
          :final indices,
          :final position,
          :final friction,
          :final restitution,
          :final isTrigger,
        ):
          _backend.addStaticTrimesh(
            id,
            vertices: vertices,
            indices: indices,
            posX: position.x,
            posY: position.y,
            posZ: position.z,
            friction: friction,
            restitution: restitution,
            isTrigger: isTrigger,
          );
        case StaticConvex(
          :final id,
          :final vertices,
          :final indices,
          :final position,
          :final friction,
          :final restitution,
          :final isTrigger,
        ):
          _backend.addStaticConvex(
            id,
            vertices: vertices,
            indices: indices,
            posX: position.x,
            posY: position.y,
            posZ: position.z,
            friction: friction,
            restitution: restitution,
            isTrigger: isTrigger,
          );
      }
      _staticColliderIds.add(collider.id);
    }

    final hf = scene.heightfield;
    if (hf != null) {
      _backend.setHeightfield(
        cellsX: hf.cellsX,
        cellsZ: hf.cellsZ,
        cellSize: hf.cellSize,
        heights: hf.heights,
        friction: hf.friction,
        restitution: hf.restitution,
      );
    }

    for (final k in scene.kinematics) {
      if (_kinematicBodies.length + _dynamicBodies.length >= maxDynamicBodies) {
        break;
      }
      final initial = k.motion.poseAt(0.0, k.position, k.rotation);
      final spec = switch (k.shape) {
        SphereShape(:final radius) => KinematicBodySpec(
          kind: DynamicShapeKind.sphere,
          x: initial.position.x,
          y: initial.position.y,
          z: initial.position.z,
          qx: initial.rotation.x,
          qy: initial.rotation.y,
          qz: initial.rotation.z,
          qw: initial.rotation.w,
          radius: radius,
          restitution: k.restitution,
          friction: k.friction,
          isTrigger: k.isTrigger,
        ),
        BoxShape(:final halfExtents) => KinematicBodySpec(
          kind: DynamicShapeKind.box,
          x: initial.position.x,
          y: initial.position.y,
          z: initial.position.z,
          qx: initial.rotation.x,
          qy: initial.rotation.y,
          qz: initial.rotation.z,
          qw: initial.rotation.w,
          halfX: halfExtents.x,
          halfY: halfExtents.y,
          halfZ: halfExtents.z,
          restitution: k.restitution,
          friction: k.friction,
          isTrigger: k.isTrigger,
        ),
        CapsuleShape(:final radius, :final height) => KinematicBodySpec(
          kind: DynamicShapeKind.capsule,
          x: initial.position.x,
          y: initial.position.y,
          z: initial.position.z,
          qx: initial.rotation.x,
          qy: initial.rotation.y,
          qz: initial.rotation.z,
          qw: initial.rotation.w,
          radius: radius,
          height: height,
          restitution: k.restitution,
          friction: k.friction,
          isTrigger: k.isTrigger,
        ),
        ConvexShape(:final vertices, :final indices) => KinematicBodySpec(
          kind: DynamicShapeKind.convex,
          x: initial.position.x,
          y: initial.position.y,
          z: initial.position.z,
          qx: initial.rotation.x,
          qy: initial.rotation.y,
          qz: initial.rotation.z,
          qw: initial.rotation.w,
          convexVertices: vertices,
          convexIndices: indices,
          restitution: k.restitution,
          friction: k.friction,
          isTrigger: k.isTrigger,
        ),
      };
      _backend.addKinematicBody(k.id, spec);
      _kinematicBodies[k.id] = k;
    }

    for (final body in scene.bodies) {
      if (_kinematicBodies.length + _dynamicBodies.length >= maxDynamicBodies) {
        break;
      }
      final despawnDid = switch (body.control) {
        PlayerBodyControl(:final did) when body.despawnOnLeave => did,
        _ => null,
      };
      _spawnBody(
        id: body.id,
        shape: body.shape,
        position: body.position,
        mass: body.mass,
        restitution: body.restitution,
        friction: body.friction,
        lockRotation: body.lockRotation,
        control: body.control,
        spawnedByDid: null,
        prefabName: null,
        despawnOnLeaveDid: despawnDid,
        maxSpeed: body.maxSpeed,
        maxForce: body.maxForce,
        maxImpulse: body.maxImpulse,
        velocity: body.velocity,
        impulse: body.impulse,
      );
    }
  }

  void _spawnBody({
    required String id,
    required PhysicsBodyShape shape,
    required Vec3 position,
    Quat rotation = Quat.identity,
    required double mass,
    required double restitution,
    required double friction,
    required bool lockRotation,
    bool fixed = false,
    required BodyControl control,
    required String? spawnedByDid,
    required String? prefabName,
    required String? despawnOnLeaveDid,
    required double? maxSpeed,
    required double? maxForce,
    required double? maxImpulse,
    Vec3? velocity,
    Vec3? impulse,
  }) {
    final spec = switch (shape) {
      SphereShape(:final radius) => DynamicBodySpec(
        kind: DynamicShapeKind.sphere,
        x: position.x,
        y: position.y,
        z: position.z,
        qx: rotation.x,
        qy: rotation.y,
        qz: rotation.z,
        qw: rotation.w,
        radius: radius,
        mass: mass,
        restitution: restitution,
        friction: friction,
        lockRotation: lockRotation,
        fixed: fixed,
      ),
      BoxShape(:final halfExtents) => DynamicBodySpec(
        kind: DynamicShapeKind.box,
        x: position.x,
        y: position.y,
        z: position.z,
        qx: rotation.x,
        qy: rotation.y,
        qz: rotation.z,
        qw: rotation.w,
        halfX: halfExtents.x,
        halfY: halfExtents.y,
        halfZ: halfExtents.z,
        mass: mass,
        restitution: restitution,
        friction: friction,
        lockRotation: lockRotation,
        fixed: fixed,
      ),
      CapsuleShape(:final radius, :final height) => DynamicBodySpec(
        kind: DynamicShapeKind.capsule,
        x: position.x,
        y: position.y,
        z: position.z,
        qx: rotation.x,
        qy: rotation.y,
        qz: rotation.z,
        qw: rotation.w,
        radius: radius,
        height: height,
        mass: mass,
        restitution: restitution,
        friction: friction,
        lockRotation: lockRotation,
        fixed: fixed,
      ),
      ConvexShape(:final vertices, :final indices) => DynamicBodySpec(
        kind: DynamicShapeKind.convex,
        x: position.x,
        y: position.y,
        z: position.z,
        qx: rotation.x,
        qy: rotation.y,
        qz: rotation.z,
        qw: rotation.w,
        convexVertices: vertices,
        convexIndices: indices,
        mass: mass,
        restitution: restitution,
        friction: friction,
        lockRotation: lockRotation,
        fixed: fixed,
      ),
    };

    _backend.addDynamicBody(id, spec);
    _dynamicBodies[id] = _ManagedDynamicBody(
      id: id,
      control: control,
      spawnedByDid: spawnedByDid,
      prefabName: prefabName,
      despawnOnLeaveDid: despawnOnLeaveDid,
      maxSpeed: maxSpeed,
      maxForce: maxForce,
      maxImpulse: maxImpulse,
    );

    if (!fixed && velocity != null) {
      final c = _clampVector(
        velocity.x,
        velocity.y,
        velocity.z,
        maxSpeed ?? hardMaxSpeed,
      );
      _backend.setLinearVelocity(id, vx: c.$1, vy: c.$2, vz: c.$3);
    }
    if (!fixed && impulse != null) {
      final c = _clampVector(
        impulse.x,
        impulse.y,
        impulse.z,
        maxImpulse ?? hardMaxImpulse,
      );
      _backend.applyImpulse(id, c.$1, c.$2, c.$3);
    }
  }

  bool _canControlBody(_PhysicsPeer peer, _ManagedDynamicBody body) =>
      switch (body.control) {
        NoBodyControl() => false,
        SharedBodyControl() => true,
        PlayerBodyControl(:final did) => peer.did == did,
      };

  bool _applyAddCustomBody(_PhysicsPeer peer, Map<String, dynamic> msg) {
    if (_customBodies.maxPerPlayer <= 0) return false;
    final id = _validId(msg['id']);
    final pos = _vec3(msg['position']);
    final rawShape = msg['shape'];
    if (id == null ||
        pos == null ||
        rawShape is! Map ||
        _staticColliderIds.contains(id) ||
        _kinematicBodies.containsKey(id)) {
      return false;
    }
    final rotation = msg['rotation'] == null
        ? Quat.identity
        : _quat(msg['rotation']);
    if (rotation == null) return false;

    final existing = _dynamicBodies[id];
    if (existing != null) {
      if (existing.spawnedByDid != peer.did || existing.prefabName != null) {
        return false;
      }
    } else {
      if (_kinematicBodies.length + _dynamicBodies.length >= maxDynamicBodies) {
        return false;
      }
      var ownedCount = 0;
      for (final b in _dynamicBodies.values) {
        if (b.spawnedByDid == peer.did && b.prefabName == null) ownedCount++;
      }
      if (ownedCount >= _customBodies.maxPerPlayer) return false;
    }

    final shape = PhysicsBodyShape.fromWire(
      Map<String, Object?>.from(rawShape),
    );
    if (!shape.fitsExtentBounds(
      _customBodies.minExtent,
      _customBodies.maxExtent,
    )) {
      return false;
    }

    final mass = _finiteNum(msg['mass']) ?? _customBodies.minMass;
    if (mass < _customBodies.minMass || mass > _customBodies.maxMass) {
      return false;
    }
    final restitution = (_finiteNum(msg['restitution']) ?? 0.3).clamp(0.0, 1.0);
    final friction = (_finiteNum(msg['friction']) ?? 0.5).clamp(0.0, 2.0);
    final lockRotation = msg['lockRotation'] == true;
    final requestedMaxSpeed = _finiteNum(msg['maxSpeed']);
    final requestedMaxForce = _finiteNum(msg['maxForce']);
    final requestedMaxImpulse = _finiteNum(msg['maxImpulse']);
    final maxSpeed = (requestedMaxSpeed ?? _customBodies.maxSpeed).clamp(
      0.01,
      _customBodies.maxSpeed,
    );
    final maxForce = (requestedMaxForce ?? _customBodies.maxForce).clamp(
      0.01,
      _customBodies.maxForce,
    );
    final maxImpulse = (requestedMaxImpulse ?? _customBodies.maxImpulse).clamp(
      0.01,
      _customBodies.maxImpulse,
    );
    final velocity = msg['velocity'] == null ? null : _vec3(msg['velocity']);
    final impulse = msg['impulse'] == null ? null : _vec3(msg['impulse']);

    _spawnBody(
      id: id,
      shape: shape,
      position: pos,
      rotation: rotation,
      mass: mass,
      restitution: restitution,
      friction: friction,
      lockRotation: lockRotation,
      control: BodyControl.player(peer.did),
      spawnedByDid: peer.did,
      prefabName: null,
      despawnOnLeaveDid: peer.did,
      maxSpeed: maxSpeed,
      maxForce: maxForce,
      maxImpulse: maxImpulse,
      velocity: velocity,
      impulse: impulse,
    );
    return true;
  }

  bool _applySpawnPrefab(_PhysicsPeer peer, Map<String, dynamic> msg) {
    final prefabName = msg['prefab'];
    final id = _validId(msg['id']);
    final pos = _vec3(msg['position']);
    if (prefabName is! String ||
        id == null ||
        pos == null ||
        _staticColliderIds.contains(id) ||
        _kinematicBodies.containsKey(id)) {
      return false;
    }
    final rotation = msg['rotation'] == null
        ? Quat.identity
        : _quat(msg['rotation']);
    if (rotation == null) return false;
    final prefab = _prefabs[prefabName];
    if (prefab == null || prefab.maxPerPlayer <= 0) return false;

    final existing = _dynamicBodies[id];
    if (existing != null) {
      if (existing.spawnedByDid != peer.did ||
          existing.prefabName != prefabName) {
        return false;
      }
    } else {
      if (_kinematicBodies.length + _dynamicBodies.length >= maxDynamicBodies) {
        return false;
      }
      var ownedCount = 0;
      for (final b in _dynamicBodies.values) {
        if (b.spawnedByDid == peer.did && b.prefabName == prefabName) {
          ownedCount++;
        }
      }
      if (ownedCount >= prefab.maxPerPlayer) return false;
    }

    final velocity = msg['velocity'] == null ? null : _vec3(msg['velocity']);
    final impulse = msg['impulse'] == null ? null : _vec3(msg['impulse']);

    _spawnBody(
      id: id,
      shape: prefab.shape,
      position: pos,
      rotation: rotation,
      mass: prefab.mass,
      restitution: prefab.restitution,
      friction: prefab.friction,
      lockRotation: prefab.lockRotation,
      fixed: prefab.isFixed,
      control: prefab.isFixed
          ? const BodyControl.none()
          : BodyControl.player(peer.did),
      spawnedByDid: peer.did,
      prefabName: prefabName,
      despawnOnLeaveDid: peer.did,
      maxSpeed: prefab.maxSpeed,
      maxForce: prefab.maxForce,
      maxImpulse: prefab.maxImpulse,
      velocity: prefab.isFixed ? null : velocity,
      impulse: prefab.isFixed ? null : impulse,
    );
    return true;
  }

  void _sendAck(int slot, int? req, {String? err, String? msg}) {
    if (req == null || _disposed || !_peers.containsKey(slot)) return;
    final sink = _sink;
    if (sink == null) return;
    final frame = Uint8List.fromList(
      utf8.encode(jsonEncode({'ack': req, 'err': ?err, 'msg': ?msg})),
    );
    sink.send(frame, targets: SlotMask.ofSlot(slot));
  }

  void _drainPendingWhileLoading() {
    while (_pendingWhileLoading.isNotEmpty) {
      final (queuedPeer, queuedCmd, queuedMsg) = _pendingWhileLoading
          .removeFirst();
      if (_peers[queuedPeer.slot] == queuedPeer) {
        _handleCommand(queuedPeer, queuedCmd, queuedMsg);
      }
    }
  }

  void _startLoadScene(
    PhysicsSceneSource source, {
    required ({int slot, int? req}) waiter,
  }) {
    _loadingScene = true;
    _loadingSceneSource = source;
    unawaited(() async {
      try {
        final nextScene = await onLoadScene!(source);
        if (_disposed) return;
        applyScene(nextScene, clearExisting: true);
        _activeSceneSource = source;
        _sceneRevision++;
        _loadingScene = false;
        _loadingSceneSource = null;
        _drainPendingWhileLoading();
        final waiters = <({int slot, int? req})>[waiter, ..._awaitingLoadScene];
        _awaitingLoadScene.clear();
        if (_peers.isNotEmpty) {
          _sendSnapshot(SlotMask.all);
        }
        for (final w in waiters) {
          _sendAck(w.slot, w.req);
        }
      } catch (error) {
        _loadingScene = false;
        _loadingSceneSource = null;
        rejectedInputs++;
        if (_disposed) return;
        final (String code, String message) = switch (error) {
          WorldException(:final code, :final message) => (code, message),
          FormatException(:final message) => ('invalid_config', message),
          _ => ('load_failed', '$error'),
        };
        _drainPendingWhileLoading();
        final waiters = <({int slot, int? req})>[waiter, ..._awaitingLoadScene];
        _awaitingLoadScene.clear();
        for (final w in waiters) {
          _sendAck(w.slot, w.req, err: code, msg: message);
        }
      }
    }());
  }

  void _handleCommand(_PhysicsPeer peer, String cmd, Map<String, dynamic> msg) {
    if (_loadingScene && _queuedDuringLoadCmds.contains(cmd)) {
      if (_pendingWhileLoading.length < 128) {
        _pendingWhileLoading.addLast((peer, cmd, msg));
      } else {
        rejectedInputs++;
      }
      return;
    }
    try {
      switch (cmd) {
        case 'loadScene':
          final req = msg['req'] is int ? msg['req'] as int : null;
          final reload = msg['reload'] == true;
          final PhysicsSceneSource source;
          try {
            source = PhysicsSceneSource.fromJson(msg['scene']);
          } on FormatException catch (e) {
            rejectedInputs++;
            _sendAck(peer.slot, req, err: 'invalid_config', msg: e.message);
            return;
          }
          if (!_loadingScene && !reload && source == _activeSceneSource) {
            _sendAck(peer.slot, req);
            return;
          }
          if (_loadingScene && !reload && source == _loadingSceneSource) {
            _awaitingLoadScene.add((slot: peer.slot, req: req));
            return;
          }
          if (_loadingScene) {
            rejectedInputs++;
            _sendAck(
              peer.slot,
              req,
              err: 'busy',
              msg: 'A physics scene load is already in progress.',
            );
            return;
          }
          if (onLoadScene == null) {
            rejectedInputs++;
            _sendAck(
              peer.slot,
              req,
              err: 'invalid_config',
              msg: 'Physics scene loader is not configured.',
            );
            return;
          }
          _startLoadScene(source, waiter: (slot: peer.slot, req: req));
        case 'addBody':
          if (!_applyAddCustomBody(peer, msg)) {
            rejectedInputs++;
          }
        case 'spawnPrefab':
          if (!_applySpawnPrefab(peer, msg)) {
            rejectedInputs++;
          }
        case 'setForce':
          final id = _validId(msg['id']);
          final f = _vec3(msg['force']);
          final body = id == null ? null : _dynamicBodies[id];
          if (body == null || f == null || !_canControlBody(peer, body)) {
            rejectedInputs++;
            return;
          }
          final cap = body.maxForce ?? hardMaxForce;
          final clamped = _clampVector(f.x, f.y, f.z, cap);
          if (clamped.$1 == 0 && clamped.$2 == 0 && clamped.$3 == 0) {
            body.clearDrivenForce();
          } else {
            body.drivenForce = Vec3(clamped.$1, clamped.$2, clamped.$3);
          }
        case 'clearForce':
          final id = _validId(msg['id']);
          final body = id == null ? null : _dynamicBodies[id];
          if (body == null || !_canControlBody(peer, body)) {
            rejectedInputs++;
            return;
          }
          body.clearDrivenForce();
        case 'applyImpulse':
          final id = _validId(msg['id']);
          final imp = _vec3(msg['impulse']);
          final body = id == null ? null : _dynamicBodies[id];
          if (body == null || imp == null || !_canControlBody(peer, body)) {
            rejectedInputs++;
            return;
          }
          final cap = body.maxImpulse ?? hardMaxImpulse;
          final clamped = _clampVector(imp.x, imp.y, imp.z, cap);
          _backend.applyImpulse(body.id, clamped.$1, clamped.$2, clamped.$3);
        case 'removeBody':
          final id = _validId(msg['id']);
          final body = id == null ? null : _dynamicBodies[id];
          if (body == null || body.spawnedByDid != peer.did) {
            rejectedInputs++;
            return;
          }
          _backend.removeDynamicBody(body.id);
          _dynamicBodies.remove(body.id);
        default:
          rejectedInputs++;
      }
    } on FormatException {
      rejectedInputs++;
    } on ArgumentError {
      rejectedInputs++;
    }
  }

  @override
  void update(double seconds) {
    if (_disposed) return;
    final h = seconds <= 0 ? 0.0 : (seconds > 0.1 ? 0.1 : seconds);
    elapsed += h;
    tick++;
    if (h == 0) return;

    final sceneTime = elapsed - _sceneStartElapsed;
    for (final k in _kinematicBodies.values) {
      final target = k.motion.poseAt(sceneTime, k.position, k.rotation);
      _backend.stepKinematicBody(
        k.id,
        nextX: target.position.x,
        nextY: target.position.y,
        nextZ: target.position.z,
        nextQx: target.rotation.x,
        nextQy: target.rotation.y,
        nextQz: target.rotation.z,
        nextQw: target.rotation.w,
        seconds: h,
      );
    }

    for (final body in _dynamicBodies.values) {
      final f = body.drivenForce;
      if (f != null) {
        _backend.applyForce(
          body.id,
          f.x,
          f.y,
          f.z,
          maxSpeed: body.maxSpeed,
          seconds: h,
        );
      }
    }

    _backend.step(h);

    if (_peers.isNotEmpty) {
      _sendSnapshot(SlotMask.all);
    }
  }

  void _sendSnapshot(SlotMask targets) {
    final sink = _sink;
    if (sink == null || targets.isEmpty) return;

    final orderedPeers = _peers.values.toList()
      ..sort((a, b) => a.joinOrder.compareTo(b.joinOrder));
    final seen = <String>{};
    final participants = <String>[
      for (final p in orderedPeers)
        if (seen.add(p.did)) p.did,
    ];

    final bodies = <String, List<num>>{};
    for (final entry in _backend.dynamicBodyPoses().entries) {
      final bp = entry.value;
      bodies[entry.key] = [
        _q3(bp.x),
        _q3(bp.y),
        _q3(bp.z),
        _q4(bp.qx),
        _q4(bp.qy),
        _q4(bp.qz),
        _q4(bp.qw),
      ];
    }

    final collisions = _backend.drainCollisions();
    final frame = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          't': tick,
          'at': DateTime.now().millisecondsSinceEpoch,
          'p': participants,
          if (_activeSceneSource != null) 's': _activeSceneSource!.toJson(),
          if (_sceneRevision > 0) 'sr': _sceneRevision,
          'b': bodies,
          if (collisions.isNotEmpty)
            'c': [
              for (final c in collisions)
                [c.bodyA, c.bodyB, c.isTrigger ? 1 : 0],
            ],
        }),
      ),
    );
    sink.send(frame, targets: targets);
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _peers.clear();
    _awaitingLoadScene.clear();
    _pendingWhileLoading.clear();
    _staticColliderIds.clear();
    _kinematicBodies.clear();
    _dynamicBodies.clear();
    _sink = null;
    _backend.dispose();
  }

  static (double, double, double) _clampVector(
    double x,
    double y,
    double z,
    double maxMagnitude,
  ) {
    final mag = math.sqrt(x * x + y * y + z * z);
    if (mag <= maxMagnitude || mag <= 1e-12) return (x, y, z);
    final scale = maxMagnitude / mag;
    return (x * scale, y * scale, z * scale);
  }

  static String? _validId(Object? raw) =>
      (raw is String && _idPattern.hasMatch(raw)) ? raw : null;

  static double? _finiteNum(Object? raw) {
    if (raw is num && raw.isFinite) return raw.toDouble();
    return null;
  }

  static Vec3? _vec3(Object? raw) {
    if (raw is! List || raw.length != 3) return null;
    final x = _finiteNum(raw[0]);
    final y = _finiteNum(raw[1]);
    final z = _finiteNum(raw[2]);
    if (x == null || y == null || z == null) return null;
    return Vec3(x, y, z);
  }

  static Quat? _quat(Object? raw) {
    if (raw is! List || raw.length != 4) return null;
    final x = _finiteNum(raw[0]);
    final y = _finiteNum(raw[1]);
    final z = _finiteNum(raw[2]);
    final w = _finiteNum(raw[3]);
    if (x == null || y == null || z == null || w == null) return null;
    try {
      return Quat(x, y, z, w).normalized();
    } on FormatException {
      return null;
    }
  }

  static double _q3(double value) => (value * 1000.0).roundToDouble() / 1000.0;
  static double _q4(double value) =>
      (value * 10000.0).roundToDouble() / 10000.0;
}
