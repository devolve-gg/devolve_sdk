import 'dart:math' as math;
import 'dart:typed_data';

import 'package:reactphysics3d_dart/reactphysics3d_dart.dart' as rp3d;

import 'physics_backend.dart';

final class _CollisionCollector extends rp3d.CollisionCallback {
  _CollisionCollector(this._labels, this._onPair);

  final Map<int, String> _labels;
  final void Function(String a, String b, bool isTrigger) _onPair;

  @override
  void onContact(rp3d.ContactCallbackData callbackData) {
    for (final pair in callbackData.contactPairs) {
      final a = _labels[pair.body1.handle.address];
      final b = _labels[pair.body2.handle.address];
      if (a == null || b == null || a == b) continue;
      final isTrigger = pair.collider1.isTrigger || pair.collider2.isTrigger;
      _onPair(a, b, isTrigger);
    }
  }
}

final class _OwnedBody {
  const _OwnedBody({required this.body, required this.shape, this.disposeData});

  final rp3d.RigidBody body;
  final rp3d.CollisionShape shape;
  final void Function()? disposeData;
}

/// Native `ReactPhysics3D` FFI implementation of [PhysicsBackend].
///
/// Treats all moving entities uniformly as rigid bodies (`sphere`, `box`,
/// `capsule`, or `convex`), supporting optional `lockRotation` for upright
/// character capsules alongside freely rotating 3D rigid bodies.
class React3dPhysicsBackend implements PhysicsBackend {
  rp3d.ReactPhysics3D? _physics;
  rp3d.PhysicsWorld? _world;

  rp3d.ReactPhysics3D? get debugEngine => _physics;

  final _staticBodies = <String, _OwnedBody>{};
  final _kinematicBodies = <String, _OwnedBody>{};
  final _pendingKinematicTargets = <String, rp3d.Transform>{};
  final _dynamicBodies = <String, _OwnedBody>{};
  final _lockedRotationIds = <String>{};
  final _fixedIds = <String>{};
  final _bodyLabels = <int, String>{};
  final _activePairs = <String>{};
  final _pendingCollisions = <BackendCollision>[];
  _OwnedBody? _heightfieldBody;

  @override
  void createWorld({
    double gravityX = 0,
    double gravityY = -9.81,
    double gravityZ = 0,
  }) {
    final physics = _physics = rp3d.createReactPhysics3D();
    final world = _world = physics.createWorld();
    world.enableSleeping(false);
    world.setGravity(rp3d.Vector3(gravityX, gravityY, gravityZ));
  }

  @override
  void setGravity(double gx, double gy, double gz) {
    _world?.setGravity(rp3d.Vector3(gx, gy, gz));
  }

  rp3d.Quaternion _alongY(rp3d.Vector3 segment) {
    final direction = segment.normalized();
    final dot = direction.y;
    if (dot > 1 - 1e-9) return rp3d.Quaternion.identity();
    if (dot < -1 + 1e-9) {
      return rp3d.Quaternion.axisAngle(rp3d.Vector3(1, 0, 0), math.pi);
    }
    final axis = rp3d.Vector3(0, 1, 0).cross(direction).normalized();
    return rp3d.Quaternion.axisAngle(axis, math.acos(dot));
  }

  void _destroyOwnedBody(_OwnedBody owned) {
    _bodyLabels.remove(owned.body.handle.address);
    _world?.destroyRigidBody(owned.body);
    owned.shape.dispose();
    owned.disposeData?.call();
  }

  void _attachStaticShape(
    String id,
    rp3d.CollisionShape shape,
    double x,
    double y,
    double z,
    rp3d.Quaternion orientation,
    double friction,
    double restitution,
    bool isTrigger, {
    void Function()? disposeData,
  }) {
    removeStaticCollider(id);
    final world = _world!;
    rp3d.RigidBody? body;
    try {
      body = world.createRigidBody(
        transform: (position: rp3d.Vector3(x, y, z), orientation: orientation),
      );
      body.type = rp3d.BodyType.STATIC;
      final collider = body.addCollider(shape);
      if (isTrigger) {
        collider.setAsTrigger(true);
      } else {
        collider.material
          ..setBounciness(restitution)
          ..setFrictionCoefficient(friction);
      }
      _staticBodies[id] = _OwnedBody(
        body: body,
        shape: shape,
        disposeData: disposeData,
      );
      _bodyLabels[body.handle.address] = id;
    } catch (_) {
      if (body != null) {
        world.destroyRigidBody(body);
      }
      shape.dispose();
      disposeData?.call();
      rethrow;
    }
  }

  @override
  void addStaticBox(
    String id, {
    required double centerX,
    required double centerY,
    required double centerZ,
    required double halfX,
    required double halfY,
    required double halfZ,
    double friction = 0.5,
    double restitution = 0.3,
    bool isTrigger = false,
  }) {
    final physics = _physics!;
    _attachStaticShape(
      id,
      physics.createBoxShape(rp3d.Vector3(halfX, halfY, halfZ)),
      centerX,
      centerY,
      centerZ,
      rp3d.Quaternion.identity(),
      friction,
      restitution,
      isTrigger,
    );
  }

  @override
  void addStaticSphere(
    String id, {
    required double centerX,
    required double centerY,
    required double centerZ,
    required double radius,
    double friction = 0.5,
    double restitution = 0.3,
    bool isTrigger = false,
  }) {
    final physics = _physics!;
    _attachStaticShape(
      id,
      physics.createSphereShape(radius),
      centerX,
      centerY,
      centerZ,
      rp3d.Quaternion.identity(),
      friction,
      restitution,
      isTrigger,
    );
  }

  @override
  void addStaticCapsule(
    String id, {
    required double baseX,
    required double baseY,
    required double baseZ,
    required double topX,
    required double topY,
    required double topZ,
    required double radius,
    double friction = 0.5,
    double restitution = 0.3,
    bool isTrigger = false,
  }) {
    final physics = _physics!;
    final base = rp3d.Vector3(baseX, baseY, baseZ);
    final top = rp3d.Vector3(topX, topY, topZ);
    final segment = top - base;
    final cylinderHeight = math.max(0.01, segment.length - 2 * radius);
    final center = base + segment * 0.5;
    final orientation = segment.length > 1e-6
        ? _alongY(segment)
        : rp3d.Quaternion.identity();
    _attachStaticShape(
      id,
      physics.createCapsuleShape(radius, cylinderHeight),
      center.x,
      center.y,
      center.z,
      orientation,
      friction,
      restitution,
      isTrigger,
    );
  }

  @override
  void addStaticTrimesh(
    String id, {
    required Float32List vertices,
    required Uint32List indices,
    double posX = 0,
    double posY = 0,
    double posZ = 0,
    double friction = 0.5,
    double restitution = 0.3,
    bool isTrigger = false,
  }) {
    final physics = _physics!;
    final tva = physics.createTriangleVertexArray(
      vertices: vertices,
      indices: indices,
    );
    final rp3d.TriangleMesh mesh;
    try {
      mesh = physics.createTriangleMesh(tva);
    } finally {
      tva.dispose();
    }
    final rp3d.ConcaveMeshShape shape;
    try {
      shape = physics.createConcaveMeshShape(mesh);
    } catch (_) {
      mesh.dispose();
      rethrow;
    }
    _attachStaticShape(
      id,
      shape,
      posX,
      posY,
      posZ,
      rp3d.Quaternion.identity(),
      friction,
      restitution,
      isTrigger,
      disposeData: mesh.dispose,
    );
  }

  @override
  void addStaticConvex(
    String id, {
    required Float32List vertices,
    Uint32List? indices,
    double posX = 0,
    double posY = 0,
    double posZ = 0,
    double friction = 0.5,
    double restitution = 0.3,
    bool isTrigger = false,
  }) {
    final physics = _physics!;
    final mesh = _convexMesh(id, vertices, indices);
    final rp3d.ConvexMeshShape shape;
    try {
      shape = physics.createConvexMeshShape(mesh);
    } catch (_) {
      mesh.dispose();
      rethrow;
    }
    _attachStaticShape(
      id,
      shape,
      posX,
      posY,
      posZ,
      rp3d.Quaternion.identity(),
      friction,
      restitution,
      isTrigger,
      disposeData: mesh.dispose,
    );
  }

  rp3d.ConvexMesh _convexMesh(
    String id,
    Float32List vertices,
    Uint32List? indices,
  ) {
    final physics = _physics!;
    if (indices != null) {
      final triangles = physics.createTriangleVertexArray(
        vertices: vertices,
        indices: indices,
      );
      try {
        return physics.createConvexMeshFromTriangles(triangles);
      } finally {
        triangles.dispose();
      }
    }
    final array = physics.createVertexArray(vertices);
    try {
      return physics.createConvexMeshFromVertices(array) ??
          (throw ArgumentError('Failed to build convex hull for "$id"'));
    } finally {
      array.dispose();
    }
  }

  @override
  void setHeightfield({
    required int cellsX,
    required int cellsZ,
    required double cellSize,
    required Float32List heights,
    double friction = 0.5,
    double restitution = 0.3,
  }) {
    final world = _world!;
    final physics = _physics!;
    final existing = _heightfieldBody;
    if (existing != null) {
      _heightfieldBody = null;
      _destroyOwnedBody(existing);
    }
    final rows = cellsZ + 1;
    final columns = cellsX + 1;
    var minHeight = heights.first;
    var maxHeight = minHeight;
    for (final h in heights) {
      if (h < minHeight) minHeight = h;
      if (h > maxHeight) maxHeight = h;
    }
    if ((maxHeight - minHeight).abs() < 1e-4) {
      maxHeight = minHeight + 0.01;
    }
    final field = physics.createHeightFieldFloat(
      rows: rows,
      columns: columns,
      heights: heights,
      minHeight: minHeight,
      maxHeight: maxHeight,
    );
    final rp3d.HeightFieldShape shape;
    try {
      shape = physics.createHeightFieldShape(
        field,
        scaling: rp3d.Vector3(cellSize, 1, cellSize),
      );
    } catch (_) {
      field.dispose();
      rethrow;
    }
    rp3d.RigidBody? body;
    try {
      body = world.createRigidBody(
        transform: (
          position: rp3d.Vector3(0, (minHeight + maxHeight) / 2, 0),
          orientation: rp3d.Quaternion.identity(),
        ),
      );
      body.type = rp3d.BodyType.STATIC;
      final collider = body.addCollider(shape);
      collider.material
        ..setBounciness(restitution)
        ..setFrictionCoefficient(friction);
      _heightfieldBody = _OwnedBody(
        body: body,
        shape: shape,
        disposeData: field.dispose,
      );
      _bodyLabels[body.handle.address] = 'heightfield';
    } catch (_) {
      if (body != null) {
        world.destroyRigidBody(body);
      }
      shape.dispose();
      field.dispose();
      rethrow;
    }
  }

  @override
  void removeStaticCollider(String id) {
    final existing = _staticBodies.remove(id);
    if (existing != null) {
      _destroyOwnedBody(existing);
    }
  }

  ({rp3d.CollisionShape shape, void Function()? disposeData}) _buildShape({
    required String id,
    required DynamicShapeKind kind,
    required double radius,
    required double halfX,
    required double halfY,
    required double halfZ,
    required double height,
    required Float32List? convexVertices,
    required Uint32List? convexIndices,
  }) {
    final physics = _physics!;
    switch (kind) {
      case DynamicShapeKind.sphere:
        return (shape: physics.createSphereShape(radius), disposeData: null);
      case DynamicShapeKind.box:
        return (
          shape: physics.createBoxShape(rp3d.Vector3(halfX, halfY, halfZ)),
          disposeData: null,
        );
      case DynamicShapeKind.capsule:
        return (
          shape: physics.createCapsuleShape(
            radius,
            math.max(0.01, height - 2 * radius),
          ),
          disposeData: null,
        );
      case DynamicShapeKind.convex:
        final verts = convexVertices;
        if (verts == null || verts.length < 12) {
          throw ArgumentError('Convex body requires >= 4 vertices');
        }
        final mesh = _convexMesh(id, verts, convexIndices);
        try {
          return (
            shape: physics.createConvexMeshShape(mesh),
            disposeData: mesh.dispose,
          );
        } catch (_) {
          mesh.dispose();
          rethrow;
        }
    }
  }

  @override
  void addKinematicBody(String id, KinematicBodySpec spec) {
    removeKinematicBody(id);
    final world = _world!;
    final built = _buildShape(
      id: id,
      kind: spec.kind,
      radius: spec.radius,
      halfX: spec.halfX,
      halfY: spec.halfY,
      halfZ: spec.halfZ,
      height: spec.height,
      convexVertices: spec.convexVertices,
      convexIndices: spec.convexIndices,
    );
    rp3d.RigidBody? body;
    try {
      body = world.createRigidBody(
        transform: (
          position: rp3d.Vector3(spec.x, spec.y, spec.z),
          orientation: rp3d.Quaternion(spec.qx, spec.qy, spec.qz, spec.qw),
        ),
      );
      body.type = rp3d.BodyType.KINEMATIC;
      final collider = body.addCollider(built.shape);
      if (spec.isTrigger) {
        collider.setAsTrigger(true);
      } else {
        collider.material
          ..setBounciness(spec.restitution)
          ..setFrictionCoefficient(spec.friction);
      }
      _kinematicBodies[id] = _OwnedBody(
        body: body,
        shape: built.shape,
        disposeData: built.disposeData,
      );
      _bodyLabels[body.handle.address] = id;
    } catch (_) {
      if (body != null) {
        world.destroyRigidBody(body);
      }
      built.shape.dispose();
      built.disposeData?.call();
      rethrow;
    }
  }

  @override
  void stepKinematicBody(
    String id, {
    required double nextX,
    required double nextY,
    required double nextZ,
    required double nextQx,
    required double nextQy,
    required double nextQz,
    required double nextQw,
    required double seconds,
  }) {
    if (seconds <= 0) return;
    final body = _kinematicBodies[id]?.body;
    if (body == null) return;
    final cur = body.transform;
    final curP = cur.position;
    final curQ = cur.orientation;
    body.linearVelocity = rp3d.Vector3(
      (nextX - curP.x) / seconds,
      (nextY - curP.y) / seconds,
      (nextZ - curP.z) / seconds,
    );

    // Shortest-arc delta quaternion: qDelta = nextQ * conjugate(curQ).
    final cx = -curQ.x, cy = -curQ.y, cz = -curQ.z, cw = curQ.w;
    var dx = nextQw * cx + nextQx * cw + nextQy * cz - nextQz * cy;
    var dy = nextQw * cy - nextQx * cz + nextQy * cw + nextQz * cx;
    var dz = nextQw * cz + nextQx * cy - nextQy * cx + nextQz * cw;
    var dw = nextQw * cw - nextQx * cx - nextQy * cy - nextQz * cz;
    if (dw < 0) {
      dx = -dx;
      dy = -dy;
      dz = -dz;
      dw = -dw;
    }
    final vLen = math.sqrt(dx * dx + dy * dy + dz * dz);
    if (vLen > 1e-8) {
      final omegaMag = (2.0 * math.atan2(vLen, dw)) / seconds;
      body.angularVelocity = rp3d.Vector3(
        (dx / vLen) * omegaMag,
        (dy / vLen) * omegaMag,
        (dz / vLen) * omegaMag,
      );
    } else {
      body.angularVelocity = rp3d.Vector3.zero();
    }

    _pendingKinematicTargets[id] = (
      position: rp3d.Vector3(nextX, nextY, nextZ),
      orientation: rp3d.Quaternion(nextQx, nextQy, nextQz, nextQw),
    );
  }

  @override
  void removeKinematicBody(String id) {
    _pendingKinematicTargets.remove(id);
    final existing = _kinematicBodies.remove(id);
    if (existing != null) {
      _destroyOwnedBody(existing);
    }
  }

  @override
  void addDynamicBody(String id, DynamicBodySpec spec) {
    removeDynamicBody(id);
    final world = _world!;
    final built = _buildShape(
      id: id,
      kind: spec.kind,
      radius: spec.radius,
      halfX: spec.halfX,
      halfY: spec.halfY,
      halfZ: spec.halfZ,
      height: spec.height,
      convexVertices: spec.convexVertices,
      convexIndices: spec.convexIndices,
    );
    final shape = built.shape;
    final disposeData = built.disposeData;

    rp3d.RigidBody? body;
    try {
      body = world.createRigidBody(
        transform: (
          position: rp3d.Vector3(spec.x, spec.y, spec.z),
          orientation: rp3d.Quaternion(spec.qx, spec.qy, spec.qz, spec.qw),
        ),
      );
      body.type = spec.fixed ? rp3d.BodyType.STATIC : rp3d.BodyType.DYNAMIC;
      final collider = body.addCollider(shape);
      collider.material
        ..setBounciness(spec.restitution)
        ..setFrictionCoefficient(spec.friction);
      if (spec.fixed) {
        _fixedIds.add(id);
      } else {
        body.updateMassPropertiesFromColliders();
        body.mass = spec.mass;
        if (spec.lockRotation) {
          _lockedRotationIds.add(id);
        }
      }
      _dynamicBodies[id] = _OwnedBody(
        body: body,
        shape: shape,
        disposeData: disposeData,
      );
      _bodyLabels[body.handle.address] = id;
    } catch (_) {
      _fixedIds.remove(id);
      _lockedRotationIds.remove(id);
      if (body != null) {
        world.destroyRigidBody(body);
      }
      shape.dispose();
      disposeData?.call();
      rethrow;
    }
  }

  @override
  void setLinearVelocity(String id, {double? vx, double? vy, double? vz}) {
    if (_fixedIds.contains(id)) return;
    final body = _dynamicBodies[id]?.body;
    if (body == null) return;
    final v = body.linearVelocity;
    body.linearVelocity = rp3d.Vector3(vx ?? v.x, vy ?? v.y, vz ?? v.z);
    if (_lockedRotationIds.contains(id)) {
      body.angularVelocity = rp3d.Vector3.zero();
    }
  }

  @override
  void applyForce(
    String id,
    double fx,
    double fy,
    double fz, {
    double? maxSpeed,
    required double seconds,
  }) {
    if (_fixedIds.contains(id) || seconds <= 0) return;
    final body = _dynamicBodies[id]?.body;
    if (body == null) return;
    final fMag = math.sqrt(fx * fx + fy * fy + fz * fz);
    if (fMag <= 1e-9) return;

    var adjFx = fx;
    var adjFy = fy;
    var adjFz = fz;
    if (maxSpeed != null) {
      final m = body.mass;
      if (m <= 0) return;
      final v = body.linearVelocity;
      final vAlong = (v.x * fx + v.y * fy + v.z * fz) / fMag;
      if (vAlong >= maxSpeed) return;
      final maxAllowedForce = (maxSpeed - vAlong) * m / seconds;
      if (fMag > maxAllowedForce) {
        final scale = maxAllowedForce / fMag;
        adjFx *= scale;
        adjFy *= scale;
        adjFz *= scale;
      }
    }
    body.applyForce(rp3d.Vector3(adjFx, adjFy, adjFz));
  }

  @override
  void applyImpulse(String id, double ix, double iy, double iz) {
    if (_fixedIds.contains(id)) return;
    final body = _dynamicBodies[id]?.body;
    if (body == null) return;
    final m = body.mass;
    if (m <= 0) return;
    final v = body.linearVelocity;
    body.linearVelocity = rp3d.Vector3(
      v.x + ix / m,
      v.y + iy / m,
      v.z + iz / m,
    );
  }

  @override
  void removeDynamicBody(String id) {
    _fixedIds.remove(id);
    _lockedRotationIds.remove(id);
    final existing = _dynamicBodies.remove(id);
    if (existing != null) {
      _destroyOwnedBody(existing);
    }
  }

  @override
  void clearScene() {
    for (final owned in _staticBodies.values) {
      _destroyOwnedBody(owned);
    }
    for (final owned in _kinematicBodies.values) {
      _destroyOwnedBody(owned);
    }
    for (final owned in _dynamicBodies.values) {
      _destroyOwnedBody(owned);
    }
    final heightfield = _heightfieldBody;
    if (heightfield != null) {
      _heightfieldBody = null;
      _destroyOwnedBody(heightfield);
    }
    _staticBodies.clear();
    _kinematicBodies.clear();
    _pendingKinematicTargets.clear();
    _dynamicBodies.clear();
    _fixedIds.clear();
    _lockedRotationIds.clear();
    _activePairs.clear();
    _pendingCollisions.clear();
  }

  @override
  void step(double seconds) {
    final world = _world!;
    for (final id in _lockedRotationIds) {
      _dynamicBodies[id]?.body.angularVelocity = rp3d.Vector3.zero();
    }
    world.update(seconds);
    if (_pendingKinematicTargets.isNotEmpty) {
      for (final entry in _pendingKinematicTargets.entries) {
        final body = _kinematicBodies[entry.key]?.body;
        if (body != null) {
          body.setTransform(entry.value);
          body.linearVelocity = rp3d.Vector3.zero();
          body.angularVelocity = rp3d.Vector3.zero();
        }
      }
      _pendingKinematicTargets.clear();
    }
    for (final id in _lockedRotationIds) {
      final body = _dynamicBodies[id]?.body;
      if (body != null) {
        body.angularVelocity = rp3d.Vector3.zero();
        body.setTransform((
          position: body.transform.position.clone(),
          orientation: rp3d.Quaternion.identity(),
        ));
      }
    }

    if (_dynamicBodies.isNotEmpty || _kinematicBodies.isNotEmpty) {
      final nextPairs = <String>{};
      final collector = _CollisionCollector(_bodyLabels, (a, b, isTrigger) {
        final pairKey = a.compareTo(b) <= 0 ? '$a|$b' : '$b|$a';
        if (nextPairs.add(pairKey) && !_activePairs.contains(pairKey)) {
          _pendingCollisions.add(
            BackendCollision(bodyA: a, bodyB: b, isTrigger: isTrigger),
          );
        }
      });
      world.testCollision(collector);
      world.testOverlap(collector);
      _activePairs
        ..clear()
        ..addAll(nextPairs);
    }
  }

  @override
  Map<String, DynamicBodyPose> dynamicBodyPoses() {
    if (_dynamicBodies.isEmpty && _kinematicBodies.isEmpty) return const {};
    final out = <String, DynamicBodyPose>{};
    void writePoses(Map<String, _OwnedBody> source) {
      for (final entry in source.entries) {
        final t = entry.value.body.transform;
        final p = t.position;
        final q = t.orientation;
        out[entry.key] = DynamicBodyPose(
          x: p.x,
          y: p.y,
          z: p.z,
          qx: q.x,
          qy: q.y,
          qz: q.z,
          qw: q.w,
        );
      }
    }

    writePoses(_kinematicBodies);
    writePoses(_dynamicBodies);
    return out;
  }

  @override
  List<BackendCollision> drainCollisions() {
    if (_pendingCollisions.isEmpty) return const [];
    final out = List<BackendCollision>.of(_pendingCollisions);
    _pendingCollisions.clear();
    return out;
  }

  @override
  void dispose() {
    clearScene();
    _bodyLabels.clear();
    _physics?.dispose();
    _physics = null;
    _world = null;
  }
}
