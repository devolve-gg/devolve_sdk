import 'dart:math' as math;
import 'dart:typed_data';

import 'physics_backend.dart';

/// Pure-Dart kinematic backend (Euler integration against an optional floor
/// plane at [groundY]) for deterministic unit tests without native FFI.
class KinematicBackend implements PhysicsBackend {
  KinematicBackend({this.groundY});

  final double? groundY;
  double _gx = 0;
  double _gy = -9.81;
  double _gz = 0;
  final _staticColliders = <String, _KinematicBox>{};
  final _kinematicBodies = <String, _KinematicMoving>{};
  final _dynamicBodies = <String, _KinematicDynamic>{};
  final _activePairs = <String>{};
  final _pendingCollisions = <BackendCollision>[];
  double _groundFriction = 0.5;

  int get staticColliderCount => _staticColliders.length;
  int get kinematicBodyCount => _kinematicBodies.length;
  int get dynamicBodyCount => _dynamicBodies.length;

  @override
  void createWorld({
    double gravityX = 0,
    double gravityY = -9.81,
    double gravityZ = 0,
  }) {
    _gx = gravityX;
    _gy = gravityY;
    _gz = gravityZ;
  }

  @override
  void setGravity(double gx, double gy, double gz) {
    _gx = gx;
    _gy = gy;
    _gz = gz;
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
    if (!isTrigger &&
        centerY - halfY <= (groundY ?? 0) &&
        centerY + halfY >= (groundY ?? 0) - 0.1) {
      _groundFriction = friction;
    }
    _staticColliders[id] = _KinematicBox(
      centerX,
      centerY,
      centerZ,
      halfX,
      halfY,
      halfZ,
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
    _staticColliders[id] = _KinematicBox(
      centerX,
      centerY,
      centerZ,
      radius,
      radius,
      radius,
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
    _staticColliders[id] = _KinematicBox(
      (baseX + topX) / 2,
      (baseY + topY) / 2,
      (baseZ + topZ) / 2,
      radius,
      ((topY - baseY).abs() / 2) + radius,
      radius,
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
    final (cx, cy, cz, hx, hy, hz) = _aabb(vertices);
    _staticColliders[id] = _KinematicBox(
      posX + cx,
      posY + cy,
      posZ + cz,
      hx,
      hy,
      hz,
      isTrigger,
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
    final (cx, cy, cz, hx, hy, hz) = _aabb(vertices, indices);
    _staticColliders[id] = _KinematicBox(
      posX + cx,
      posY + cy,
      posZ + cz,
      hx,
      hy,
      hz,
      isTrigger,
    );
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
    _groundFriction = friction;
  }

  @override
  void removeStaticCollider(String id) {
    _staticColliders.remove(id);
  }

  (double extentXZ, double extentY) _shapeExtents(
    DynamicShapeKind kind,
    double radius,
    double halfX,
    double halfY,
    double height,
    Float32List? convexVertices,
    Uint32List? convexIndices,
  ) => switch (kind) {
    DynamicShapeKind.sphere => (radius, radius),
    DynamicShapeKind.box => (halfX, halfY),
    DynamicShapeKind.capsule => (radius, height / 2),
    DynamicShapeKind.convex => () {
      final (_, _, _, hx, hy, hz) = _aabb(convexVertices!, convexIndices);
      return (math.max(hx, hz), hy);
    }(),
  };

  @override
  void addKinematicBody(String id, KinematicBodySpec spec) {
    final (extentXZ, extentY) = _shapeExtents(
      spec.kind,
      spec.radius,
      spec.halfX,
      spec.halfY,
      spec.height,
      spec.convexVertices,
      spec.convexIndices,
    );
    _kinematicBodies[id] = _KinematicMoving(
      spec.x,
      spec.y,
      spec.z,
      spec.qx,
      spec.qy,
      spec.qz,
      spec.qw,
      extentXZ,
      extentY,
      spec.isTrigger,
    );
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
    final k = _kinematicBodies[id];
    if (k == null) return;
    k
      ..x = nextX
      ..y = nextY
      ..z = nextZ
      ..qx = nextQx
      ..qy = nextQy
      ..qz = nextQz
      ..qw = nextQw;
  }

  @override
  void removeKinematicBody(String id) {
    _kinematicBodies.remove(id);
  }

  @override
  void addDynamicBody(String id, DynamicBodySpec spec) {
    final (extentXZ, extentY) = _shapeExtents(
      spec.kind,
      spec.radius,
      spec.halfX,
      spec.halfY,
      spec.height,
      spec.convexVertices,
      spec.convexIndices,
    );
    _dynamicBodies[id] = _KinematicDynamic(
      spec.x,
      spec.y,
      spec.z,
      spec.qx,
      spec.qy,
      spec.qz,
      spec.qw,
      spec.mass,
      spec.friction,
      extentXZ,
      extentY,
      spec.fixed,
    );
  }

  @override
  void setLinearVelocity(String id, {double? vx, double? vy, double? vz}) {
    final b = _dynamicBodies[id];
    if (b == null || b.fixed) return;
    if (vx != null) b.vx = vx;
    if (vy != null) b.vy = vy;
    if (vz != null) b.vz = vz;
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
    final b = _dynamicBodies[id];
    if (b == null || b.fixed || b.mass <= 0 || seconds <= 0) return;
    final fMag = math.sqrt(fx * fx + fy * fy + fz * fz);
    if (fMag <= 1e-9) return;
    var adjFx = fx;
    var adjFy = fy;
    var adjFz = fz;
    if (maxSpeed != null) {
      final vAlong = (b.vx * fx + b.vy * fy + b.vz * fz) / fMag;
      if (vAlong >= maxSpeed) return;
      final maxAllowedForce = (maxSpeed - vAlong) * b.mass / seconds;
      if (fMag > maxAllowedForce) {
        final scale = maxAllowedForce / fMag;
        adjFx *= scale;
        adjFy *= scale;
        adjFz *= scale;
      }
    }
    b.vx += (adjFx / b.mass) * seconds;
    b.vy += (adjFy / b.mass) * seconds;
    b.vz += (adjFz / b.mass) * seconds;
  }

  @override
  void applyImpulse(String id, double ix, double iy, double iz) {
    final b = _dynamicBodies[id];
    if (b == null || b.fixed || b.mass <= 0) return;
    b.vx += ix / b.mass;
    b.vy += iy / b.mass;
    b.vz += iz / b.mass;
  }

  @override
  void removeDynamicBody(String id) {
    _dynamicBodies.remove(id);
  }

  @override
  void clearScene() {
    _staticColliders.clear();
    _kinematicBodies.clear();
    _dynamicBodies.clear();
    _activePairs.clear();
    _pendingCollisions.clear();
    _groundFriction = 0.5;
  }

  @override
  void step(double seconds) {
    final floor = groundY;
    for (final dyn in _dynamicBodies.values) {
      if (dyn.fixed) continue;
      dyn.vx += _gx * seconds;
      dyn.vy += _gy * seconds;
      dyn.vz += _gz * seconds;
      dyn.x += dyn.vx * seconds;
      dyn.y += dyn.vy * seconds;
      dyn.z += dyn.vz * seconds;
      if (floor != null && dyn.y - dyn.halfY <= floor && dyn.vy <= 0) {
        dyn.y = floor + dyn.halfY;
        dyn.vy = 0;
        final mu = dyn.friction * _groundFriction;
        if (mu > 0) {
          final speedXZ = math.sqrt(dyn.vx * dyn.vx + dyn.vz * dyn.vz);
          if (speedXZ > 1e-6) {
            final drop = mu * _gy.abs() * seconds;
            final scale = math.max(0.0, speedXZ - drop) / speedXZ;
            dyn.vx *= scale;
            dyn.vz *= scale;
          }
        }
      }
    }

    final nextPairs = <String>{};
    void recordPair(String a, String b, bool isTrigger) {
      final key = a.compareTo(b) <= 0 ? '$a|$b' : '$b|$a';
      if (nextPairs.add(key) && !_activePairs.contains(key)) {
        _pendingCollisions.add(
          BackendCollision(bodyA: a, bodyB: b, isTrigger: isTrigger),
        );
      }
    }

    for (final entry in _staticColliders.entries) {
      if (!entry.value.isTrigger) continue;
      final box = entry.value;
      for (final dynEntry in _dynamicBodies.entries) {
        final d = dynEntry.value;
        if ((d.x - box.cx).abs() <= box.hx + d.halfXZ &&
            (d.y - box.cy).abs() <= box.hy + d.halfY &&
            (d.z - box.cz).abs() <= box.hz + d.halfXZ) {
          recordPair(dynEntry.key, entry.key, true);
        }
      }
    }

    for (final kEntry in _kinematicBodies.entries) {
      final k = kEntry.value;
      for (final dynEntry in _dynamicBodies.entries) {
        final d = dynEntry.value;
        if ((d.x - k.x).abs() <= k.halfXZ + d.halfXZ &&
            (d.y - k.y).abs() <= k.halfY + d.halfY &&
            (d.z - k.z).abs() <= k.halfXZ + d.halfXZ) {
          recordPair(dynEntry.key, kEntry.key, k.isTrigger);
        }
      }
    }
    _activePairs
      ..clear()
      ..addAll(nextPairs);
  }

  @override
  Map<String, DynamicBodyPose> dynamicBodyPoses() => {
    for (final e in _kinematicBodies.entries)
      e.key: DynamicBodyPose(
        x: e.value.x,
        y: e.value.y,
        z: e.value.z,
        qx: e.value.qx,
        qy: e.value.qy,
        qz: e.value.qz,
        qw: e.value.qw,
      ),
    for (final e in _dynamicBodies.entries)
      e.key: DynamicBodyPose(
        x: e.value.x,
        y: e.value.y,
        z: e.value.z,
        qx: e.value.qx,
        qy: e.value.qy,
        qz: e.value.qz,
        qw: e.value.qw,
      ),
  };

  @override
  List<BackendCollision> drainCollisions() {
    if (_pendingCollisions.isEmpty) return const [];
    final out = List<BackendCollision>.of(_pendingCollisions);
    _pendingCollisions.clear();
    return out;
  }

  @override
  void dispose() {
    _staticColliders.clear();
    _kinematicBodies.clear();
    _dynamicBodies.clear();
    _activePairs.clear();
    _pendingCollisions.clear();
  }
}

final class _KinematicMoving {
  _KinematicMoving(
    this.x,
    this.y,
    this.z,
    this.qx,
    this.qy,
    this.qz,
    this.qw,
    this.halfXZ,
    this.halfY,
    this.isTrigger,
  );
  double x, y, z, qx, qy, qz, qw;
  final double halfXZ;
  final double halfY;
  final bool isTrigger;
}

final class _KinematicBox {
  _KinematicBox(
    this.cx,
    this.cy,
    this.cz,
    this.hx,
    this.hy,
    this.hz,
    this.isTrigger,
  );
  final double cx, cy, cz, hx, hy, hz;
  final bool isTrigger;
}

final class _KinematicDynamic {
  _KinematicDynamic(
    this.x,
    this.y,
    this.z,
    this.qx,
    this.qy,
    this.qz,
    this.qw,
    this.mass,
    this.friction,
    this.halfXZ,
    this.halfY,
    this.fixed,
  );
  double x, y, z;
  final double qx, qy, qz, qw;
  final double mass;
  final double friction;
  final double halfXZ;
  final double halfY;
  final bool fixed;
  double vx = 0, vy = 0, vz = 0;
}

(double cx, double cy, double cz, double hx, double hy, double hz) _aabb(
  Float32List vertices, [
  Uint32List? indices,
]) {
  final count = indices?.length ?? vertices.length ~/ 3;
  if (count == 0) return (0, 0, 0, 0.5, 0.5, 0.5);
  final first = (indices?[0] ?? 0) * 3;
  var minX = vertices[first], maxX = minX;
  var minY = vertices[first + 1], maxY = minY;
  var minZ = vertices[first + 2], maxZ = minZ;
  for (var vertex = 1; vertex < count; vertex++) {
    final i = (indices?[vertex] ?? vertex) * 3;
    final x = vertices[i], y = vertices[i + 1], z = vertices[i + 2];
    if (x < minX) minX = x;
    if (x > maxX) maxX = x;
    if (y < minY) minY = y;
    if (y > maxY) maxY = y;
    if (z < minZ) minZ = z;
    if (z > maxZ) maxZ = z;
  }
  return (
    (minX + maxX) * 0.5,
    (minY + maxY) * 0.5,
    (minZ + maxZ) * 0.5,
    math.max(0.01, (maxX - minX) * 0.5),
    math.max(0.01, (maxY - minY) * 0.5),
    math.max(0.01, (maxZ - minZ) * 0.5),
  );
}
