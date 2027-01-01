import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'world_enums.dart';

/// MIME type for `.dphys` binary 3D physics scenes stored in Game Builds or PDS blobs.
const physicsSceneMimeType = 'application/vnd.devolve.physics';

final _idPattern = RegExp(r'^[A-Za-z0-9._:-]{1,64}$');
final _didPattern = RegExp(r'^did:[a-z]+:[A-Za-z0-9.%:_-]+$');
final _cidPattern = RegExp(r'^[A-Za-z0-9]{8,128}$');

T _parseEnum<T extends WorldValue>(
  List<T> values,
  Object? raw,
  String context,
) {
  if (raw is! String) {
    throw FormatException('$context must be a string enum value');
  }
  for (final value in values) {
    if (value.wireValue == raw) return value;
  }
  throw FormatException('Unsupported $context value: $raw');
}

/// Whether a [PhysicsPrefab] Runtime Object moves under forces (`dynamic`)
/// or stays locked in place as immovable geometry (`fixed`).
enum BodyMotion implements WorldValue {
  dynamic('dynamic'),
  fixed('fixed');

  const BodyMotion(this.wireValue);
  @override
  final String wireValue;

  static BodyMotion fromWire(Object? raw) =>
      _parseEnum(values, raw, 'BodyMotion');
}

/// Who can drive velocity or apply impulses to a dynamic rigid body.
enum BodyControlKind implements WorldValue {
  none('none'),
  anyone('anyone'),
  player('player');

  const BodyControlKind(this.wireValue);
  @override
  final String wireValue;

  static BodyControlKind fromWire(Object? raw) =>
      _parseEnum(values, raw, 'BodyControlKind');
}

/// Shape family for a dynamic rigid body.
enum BodyShapeKind implements WorldValue {
  sphere('sphere'),
  box('box'),
  capsule('capsule'),
  convex('convex');

  const BodyShapeKind(this.wireValue);
  @override
  final String wireValue;

  static BodyShapeKind fromWire(Object? raw) =>
      _parseEnum(values, raw, 'BodyShapeKind');
}

/// Shape family for a static collider in a [PhysicsScene].
enum ColliderShapeKind implements WorldValue {
  box('box'),
  sphere('sphere'),
  capsule('capsule'),
  trimesh('trimesh'),
  convex('convex');

  const ColliderShapeKind(this.wireValue);
  @override
  final String wireValue;

  static ColliderShapeKind fromWire(Object? raw) =>
      _parseEnum(values, raw, 'ColliderShapeKind');
}

/// Whether a collider or collision event is solid contact or a pass-through trigger.
enum CollisionKind implements WorldValue {
  contact('contact'),
  trigger('trigger');

  const CollisionKind(this.wireValue);
  @override
  final String wireValue;

  static CollisionKind fromWire(Object? raw) =>
      _parseEnum(values, raw, 'CollisionKind');
}

/// Periodic path family for a baked kinematic obstacle or platform.
enum KinematicMotionKind implements WorldValue {
  linear('linear'),
  spin('spin'),
  pendulum('pendulum');

  const KinematicMotionKind(this.wireValue);
  @override
  final String wireValue;

  static KinematicMotionKind fromWire(Object? raw) =>
      _parseEnum(values, raw, 'KinematicMotionKind');
}

/// Interpolation curve for [LinearKinematicMotion].
enum KinematicCurve implements WorldValue {
  sine('sine'),
  triangle('triangle');

  const KinematicCurve(this.wireValue);
  @override
  final String wireValue;

  static KinematicCurve fromWire(Object? raw) =>
      _parseEnum(values, raw, 'KinematicCurve');
}

/// Origin of a World's `.dphys` physics scene.
enum PhysicsSceneSourceKind implements WorldValue {
  asset('asset'),
  blob('blob');

  const PhysicsSceneSourceKind(this.wireValue);
  @override
  final String wireValue;

  static PhysicsSceneSourceKind fromWire(Object? raw) =>
      _parseEnum(values, raw, 'PhysicsSceneSourceKind');
}

/// Immutable 3D vector in meters or simulation units.
final class Vec3 {
  const Vec3(this.x, this.y, this.z);

  factory Vec3.fromJson(Object? raw) {
    if (raw is! List ||
        raw.length != 3 ||
        raw.any((v) => v is! num || !v.isFinite)) {
      throw const FormatException('Vec3 must be a finite 3-element number array');
    }
    return Vec3(
      (raw[0] as num).toDouble(),
      (raw[1] as num).toDouble(),
      (raw[2] as num).toDouble(),
    );
  }

  static const zero = Vec3(0.0, 0.0, 0.0);
  static const earthGravity = Vec3(0.0, -9.81, 0.0);

  final double x;
  final double y;
  final double z;

  bool get isFinite => x.isFinite && y.isFinite && z.isFinite;

  double get length => math.sqrt(x * x + y * y + z * z);

  Vec3 operator +(Vec3 other) => Vec3(x + other.x, y + other.y, z + other.z);

  Vec3 operator -(Vec3 other) => Vec3(x - other.x, y - other.y, z - other.z);

  Vec3 operator *(double scalar) => Vec3(x * scalar, y * scalar, z * scalar);

  double dot(Vec3 other) => x * other.x + y * other.y + z * other.z;

  Vec3 cross(Vec3 other) => Vec3(
    y * other.z - z * other.y,
    z * other.x - x * other.z,
    x * other.y - y * other.x,
  );

  /// Returns a unit-length copy of this vector, throwing on zero/non-finite.
  Vec3 normalized([String context = 'Vec3']) {
    requireFinite(context);
    final len = length;
    if (!len.isFinite || len < 1e-6) {
      throw FormatException('$context magnitude must be positive');
    }
    return Vec3(x / len, y / len, z / len);
  }

  void requireFinite(String context) {
    if (!isFinite) {
      throw FormatException('$context coordinates must be finite');
    }
  }

  List<double> toJson() => [x, y, z];

  @override
  bool operator ==(Object other) =>
      other is Vec3 && x == other.x && y == other.y && z == other.z;

  @override
  int get hashCode => Object.hash(x, y, z);

  @override
  String toString() => 'Vec3($x, $y, $z)';
}

/// Immutable unit quaternion `(x, y, z, w)`.
final class Quat {
  const Quat(this.x, this.y, this.z, this.w);

  factory Quat.fromJson(Object? raw) {
    if (raw is! List ||
        raw.length != 4 ||
        raw.any((v) => v is! num || !v.isFinite)) {
      throw const FormatException('Quat must be a finite 4-element number array');
    }
    return Quat(
      (raw[0] as num).toDouble(),
      (raw[1] as num).toDouble(),
      (raw[2] as num).toDouble(),
      (raw[3] as num).toDouble(),
    );
  }

  static const identity = Quat(0.0, 0.0, 0.0, 1.0);

  /// Creates a unit quaternion representing [radians] rotation around [axis].
  factory Quat.axisAngle(Vec3 axis, double radians) {
    if (!radians.isFinite) {
      throw const FormatException('Quat.axisAngle radians must be finite');
    }
    final n = axis.normalized('Quat.axisAngle.axis');
    final half = radians * 0.5;
    final s = math.sin(half);
    return Quat(n.x * s, n.y * s, n.z * s, math.cos(half)).normalized('Quat');
  }

  final double x;
  final double y;
  final double z;
  final double w;

  Quat get conjugate => Quat(-x, -y, -z, w);

  Quat operator *(Quat other) => Quat(
    w * other.x + x * other.w + y * other.z - z * other.y,
    w * other.y - x * other.z + y * other.w + z * other.x,
    w * other.z + x * other.y - y * other.x + z * other.w,
    w * other.w - x * other.x - y * other.y - z * other.z,
  );

  /// Rotates [v] by this quaternion (assumed unit length).
  Vec3 rotate(Vec3 v) {
    final qVec = Vec3(x, y, z);
    final t = qVec.cross(v) * 2.0;
    return v + (t * w) + qVec.cross(t);
  }

  List<double> toJson() => [x, y, z, w];

  /// Returns a finite unit-length copy of this quaternion, rejecting zero or
  /// non-finite components.
  Quat normalized([String context = 'Quat']) {
    if (!x.isFinite || !y.isFinite || !z.isFinite || !w.isFinite) {
      throw FormatException('$context must contain finite numbers');
    }
    final len = math.sqrt(x * x + y * y + z * z + w * w);
    if (!len.isFinite || len < 1e-6) {
      throw FormatException('$context magnitude must be positive');
    }
    return Quat(x / len, y / len, z / len, w / len);
  }

  /// Shortest-arc normalized spherical linear approximation between [a] and [b].
  static Quat slerp(Quat a, Quat b, double t) {
    final u = t.clamp(0.0, 1.0);
    var bx = b.x, by = b.y, bz = b.z, bw = b.w;
    final dot = a.x * bx + a.y * by + a.z * bz + a.w * bw;
    if (dot < 0) {
      bx = -bx;
      by = -by;
      bz = -bz;
      bw = -bw;
    }
    var rx = a.x + (bx - a.x) * u;
    var ry = a.y + (by - a.y) * u;
    var rz = a.z + (bz - a.z) * u;
    var rw = a.w + (bw - a.w) * u;
    final len = math.sqrt(rx * rx + ry * ry + rz * rz + rw * rw);
    if (len > 1e-8) {
      rx /= len;
      ry /= len;
      rz /= len;
      rw /= len;
    } else {
      return Quat.identity;
    }
    return Quat(rx, ry, rz, rw);
  }

  @override
  bool operator ==(Object other) =>
      other is Quat &&
      x == other.x &&
      y == other.y &&
      z == other.z &&
      w == other.w;

  @override
  int get hashCode => Object.hash(x, y, z, w);

  @override
  String toString() => 'Quat($x, $y, $z, $w)';
}

/// Typed reference to a `.dphys` physics scene stored on `world.config['physics']`.
sealed class PhysicsSceneSource {
  const PhysicsSceneSource();

  /// Reference a `.dphys` asset bundled in the publisher's signed Game Build.
  const factory PhysicsSceneSource.asset(String path) = AssetPhysicsScene;

  /// Reference a `.dphys` blob uploaded to an AT Protocol PDS repository.
  const factory PhysicsSceneSource.blob({
    required String did,
    required String cid,
  }) = BlobPhysicsScene;

  PhysicsSceneSourceKind get kind;

  void validate();

  Map<String, Object> toJson() {
    validate();
    return switch (this) {
      AssetPhysicsScene(:final path) => {
        'kind': PhysicsSceneSourceKind.asset.wireValue,
        'path': path,
      },
      BlobPhysicsScene(:final did, :final cid) => {
        'kind': PhysicsSceneSourceKind.blob.wireValue,
        'did': did,
        'cid': cid,
      },
    };
  }

  static PhysicsSceneSource fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('PhysicsSceneSource must be an object');
    }
    final kind = PhysicsSceneSourceKind.fromWire(raw['kind']);
    final source = switch (kind) {
      PhysicsSceneSourceKind.asset => AssetPhysicsScene(
        _reqString(raw['path'], 'AssetPhysicsScene.path'),
      ),
      PhysicsSceneSourceKind.blob => BlobPhysicsScene(
        did: _reqString(raw['did'], 'BlobPhysicsScene.did'),
        cid: _reqString(raw['cid'], 'BlobPhysicsScene.cid'),
      ),
    };
    source.validate();
    return source;
  }

  static PhysicsSceneSource? tryFromJson(Object? raw) {
    if (raw is! Map) return null;
    try {
      return PhysicsSceneSource.fromJson(raw);
    } on FormatException {
      return null;
    }
  }
}

/// A `.dphys` scene shipped in the publisher's Game Build (`./dist`).
final class AssetPhysicsScene extends PhysicsSceneSource {
  const AssetPhysicsScene(this.path);

  final String path;

  @override
  PhysicsSceneSourceKind get kind => PhysicsSceneSourceKind.asset;

  @override
  void validate() {
    if (path.isEmpty ||
        path.length > 220 ||
        path.startsWith('/') ||
        path.contains('\\') ||
        path.codeUnits.any((c) => c < 0x20 || c == 0x7f)) {
      throw const FormatException('Invalid AssetPhysicsScene path');
    }
    final segments = path.split('/');
    if (segments.any((s) => s.isEmpty || s == '.' || s == '..')) {
      throw const FormatException('Invalid AssetPhysicsScene path segments');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is AssetPhysicsScene && path == other.path;

  @override
  int get hashCode => path.hashCode;
}

/// A `.dphys` scene stored as a content-addressed blob in an AT Protocol repo.
final class BlobPhysicsScene extends PhysicsSceneSource {
  const BlobPhysicsScene({required this.did, required this.cid});

  final String did;
  final String cid;

  @override
  PhysicsSceneSourceKind get kind => PhysicsSceneSourceKind.blob;

  @override
  void validate() {
    if (!_didPattern.hasMatch(did) || did.length > 256) {
      throw const FormatException('Invalid BlobPhysicsScene DID');
    }
    if (!_cidPattern.hasMatch(cid)) {
      throw const FormatException('Invalid BlobPhysicsScene CID');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is BlobPhysicsScene && did == other.did && cid == other.cid;

  @override
  int get hashCode => Object.hash(did, cid);
}

/// Who is allowed to steer velocity or apply impulses to a dynamic rigid body.
sealed class BodyControl {
  const BodyControl();

  const factory BodyControl.none() = NoBodyControl;
  const factory BodyControl.anyone() = SharedBodyControl;
  const factory BodyControl.player(String did) = PlayerBodyControl;

  BodyControlKind get kind;

  void validate() {}

  Map<String, Object> toJson() {
    validate();
    return switch (this) {
      NoBodyControl() => {'kind': BodyControlKind.none.wireValue},
      SharedBodyControl() => {'kind': BodyControlKind.anyone.wireValue},
      PlayerBodyControl(:final did) => {
        'kind': BodyControlKind.player.wireValue,
        'did': did,
      },
    };
  }

  static BodyControl fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('BodyControl must be an object');
    }
    final control = switch (BodyControlKind.fromWire(raw['kind'])) {
      BodyControlKind.none => const NoBodyControl(),
      BodyControlKind.anyone => const SharedBodyControl(),
      BodyControlKind.player => PlayerBodyControl(
        _reqString(raw['did'], 'PlayerBodyControl.did'),
      ),
    };
    control.validate();
    return control;
  }
}

final class NoBodyControl extends BodyControl {
  const NoBodyControl();
  @override
  BodyControlKind get kind => BodyControlKind.none;
}

final class SharedBodyControl extends BodyControl {
  const SharedBodyControl();
  @override
  BodyControlKind get kind => BodyControlKind.anyone;
}

final class PlayerBodyControl extends BodyControl {
  const PlayerBodyControl(this.did);
  final String did;
  @override
  BodyControlKind get kind => BodyControlKind.player;

  @override
  void validate() {
    if (!_didPattern.hasMatch(did) || did.length > 256) {
      throw const FormatException('PlayerBodyControl requires a valid DID');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is PlayerBodyControl && did == other.did;

  @override
  int get hashCode => did.hashCode;
}

/// Per-DID guardrails for custom dynamic bodies spawned via `physics.addBody`.
final class CustomBodyRules {
  const CustomBodyRules({
    this.maxPerPlayer = 1,
    this.minExtent = 0.1,
    this.maxExtent = 2.5,
    this.minMass = 1.0,
    this.maxMass = 500.0,
    this.maxSpeed = 25.0,
    this.maxForce = 2000.0,
    this.maxImpulse = 500.0,
  });

  factory CustomBodyRules.fromJson(Map<String, Object?> json) {
    final rawMax = json['maxPerPlayer'];
    if (rawMax is! int) {
      throw const FormatException('CustomBodyRules requires integer maxPerPlayer');
    }
    final rules = CustomBodyRules(
      maxPerPlayer: rawMax,
      minExtent: _optDouble(json, 'minExtent', 'CustomBodyRules') ?? 0.1,
      maxExtent: _optDouble(json, 'maxExtent', 'CustomBodyRules') ?? 2.5,
      minMass: _optDouble(json, 'minMass', 'CustomBodyRules') ?? 1.0,
      maxMass: _optDouble(json, 'maxMass', 'CustomBodyRules') ?? 500.0,
      maxSpeed: _optDouble(json, 'maxSpeed', 'CustomBodyRules') ?? 25.0,
      maxForce: _optDouble(json, 'maxForce', 'CustomBodyRules') ?? 2000.0,
      maxImpulse: _optDouble(json, 'maxImpulse', 'CustomBodyRules') ?? 500.0,
    );
    rules.validate();
    return rules;
  }

  static const disabled = CustomBodyRules(maxPerPlayer: 0);

  final int maxPerPlayer;
  final double minExtent;
  final double maxExtent;
  final double minMass;
  final double maxMass;
  final double maxSpeed;
  final double maxForce;
  final double maxImpulse;

  void validate() {
    if (maxPerPlayer < 0 || maxPerPlayer > 64) {
      throw const FormatException('CustomBodyRules.maxPerPlayer must be 0..64');
    }
    if (maxPerPlayer == 0) return;
    if (!minExtent.isFinite ||
        !maxExtent.isFinite ||
        minExtent < 0.01 ||
        maxExtent > 50.0 ||
        minExtent > maxExtent) {
      throw const FormatException('CustomBodyRules extents must be 0.01..50.0');
    }
    if (!minMass.isFinite ||
        !maxMass.isFinite ||
        minMass < 0.01 ||
        maxMass > 10000.0 ||
        minMass > maxMass) {
      throw const FormatException('CustomBodyRules mass must be 0.01..10000.0');
    }
    if (!maxSpeed.isFinite || maxSpeed < 0.01 || maxSpeed > 200.0) {
      throw const FormatException('CustomBodyRules.maxSpeed must be 0.01..200.0');
    }
    if (!maxForce.isFinite || maxForce < 0.01 || maxForce > 100000.0) {
      throw const FormatException('CustomBodyRules.maxForce must be 0.01..100000.0');
    }
    if (!maxImpulse.isFinite || maxImpulse < 0.01 || maxImpulse > 10000.0) {
      throw const FormatException(
        'CustomBodyRules.maxImpulse must be 0.01..10000.0',
      );
    }
  }

  Map<String, Object> toJson() {
    validate();
    return {
      'maxPerPlayer': maxPerPlayer,
      'minExtent': minExtent,
      'maxExtent': maxExtent,
      'minMass': minMass,
      'maxMass': maxMass,
      'maxSpeed': maxSpeed,
      'maxForce': maxForce,
      'maxImpulse': maxImpulse,
    };
  }
}

/// Collision shape of a dynamic rigid body.
sealed class PhysicsBodyShape {
  const PhysicsBodyShape();

  BodyShapeKind get kind;

  void validate();

  /// Returns `true` when every shape half-extent / radius is within bounds.
  bool fitsExtentBounds(double minExtent, double maxExtent);

  int get triangleCount => 0;

  Map<String, Object> toWire() {
    validate();
    return switch (this) {
      SphereShape(:final radius) => {
        'kind': BodyShapeKind.sphere.wireValue,
        'radius': radius,
      },
      BoxShape(:final halfExtents) => {
        'kind': BodyShapeKind.box.wireValue,
        'halfExtents': halfExtents.toJson(),
      },
      CapsuleShape(:final radius, :final height) => {
        'kind': BodyShapeKind.capsule.wireValue,
        'radius': radius,
        'height': height,
      },
      ConvexShape(:final vertices, :final indices) => {
        'kind': BodyShapeKind.convex.wireValue,
        'verticesB64': base64Encode(_encodeFloat32(vertices)),
        if (indices != null) 'indicesB64': base64Encode(_encodeUint32(indices)),
      },
    };
  }

  static PhysicsBodyShape fromWire(Map<String, Object?> wire) {
    final kind = BodyShapeKind.fromWire(wire['kind'] ?? wire['type']);
    final shape = switch (kind) {
      BodyShapeKind.sphere => SphereShape(
        radius: _reqDouble(wire, 'radius', 'SphereShape'),
      ),
      BodyShapeKind.box => BoxShape(halfExtents: Vec3.fromJson(wire['halfExtents'])),
      BodyShapeKind.capsule => CapsuleShape(
        radius: _reqDouble(wire, 'radius', 'CapsuleShape'),
        height: _reqDouble(wire, 'height', 'CapsuleShape'),
      ),
      BodyShapeKind.convex => ConvexShape(
        vertices: _readWireFloat32(
          wire,
          b64Key: 'verticesB64',
          listKey: 'vertices',
          context: 'ConvexShape.vertices',
        ),
        indices: _readOptionalWireUint32(
          wire,
          b64Key: 'indicesB64',
          listKey: 'indices',
          context: 'ConvexShape.indices',
        ),
      ),
    };
    shape.validate();
    return shape;
  }
}

final class SphereShape extends PhysicsBodyShape {
  const SphereShape({required this.radius});
  final double radius;

  @override
  BodyShapeKind get kind => BodyShapeKind.sphere;

  @override
  void validate() {
    if (!radius.isFinite || radius < 0.01 || radius > 50.0) {
      throw const FormatException('SphereShape.radius must be 0.01..50.0');
    }
  }

  @override
  bool fitsExtentBounds(double minExtent, double maxExtent) =>
      radius >= minExtent && radius <= maxExtent;
}

final class BoxShape extends PhysicsBodyShape {
  const BoxShape({required this.halfExtents});
  final Vec3 halfExtents;

  @override
  BodyShapeKind get kind => BodyShapeKind.box;

  @override
  void validate() {
    halfExtents.requireFinite('BoxShape.halfExtents');
    if (halfExtents.x < 0.01 ||
        halfExtents.x > 50.0 ||
        halfExtents.y < 0.01 ||
        halfExtents.y > 50.0 ||
        halfExtents.z < 0.01 ||
        halfExtents.z > 50.0) {
      throw const FormatException('BoxShape.halfExtents must be 0.01..50.0');
    }
  }

  @override
  bool fitsExtentBounds(double minExtent, double maxExtent) =>
      halfExtents.x >= minExtent &&
      halfExtents.x <= maxExtent &&
      halfExtents.y >= minExtent &&
      halfExtents.y <= maxExtent &&
      halfExtents.z >= minExtent &&
      halfExtents.z <= maxExtent;
}

final class CapsuleShape extends PhysicsBodyShape {
  const CapsuleShape({required this.radius, required this.height});
  final double radius;
  final double height;

  @override
  BodyShapeKind get kind => BodyShapeKind.capsule;

  @override
  void validate() {
    if (!radius.isFinite || radius < 0.01 || radius > 50.0) {
      throw const FormatException('CapsuleShape.radius must be 0.01..50.0');
    }
    if (!height.isFinite || height < radius * 2 + 0.01 || height > 100.0) {
      throw const FormatException(
        'CapsuleShape.height must exceed 2 * radius and be <= 100.0',
      );
    }
  }

  @override
  bool fitsExtentBounds(double minExtent, double maxExtent) {
    final halfHeight = height * 0.5;
    return radius >= minExtent &&
        radius <= maxExtent &&
        halfHeight >= minExtent &&
        halfHeight <= maxExtent;
  }
}

final class ConvexShape extends PhysicsBodyShape {
  ConvexShape({required this.vertices, this.indices});

  final Float32List vertices;
  final Uint32List? indices;

  @override
  BodyShapeKind get kind => BodyShapeKind.convex;

  @override
  int get triangleCount {
    if (indices != null) return indices!.length ~/ 3;
    return vertices.length ~/ 9;
  }

  @override
  void validate() {
    _validateVertices(vertices, minFloats: 12, context: 'ConvexShape.vertices');
    if (indices != null) {
      _validateIndices(
        indices!,
        vertexCount: vertices.length ~/ 3,
        context: 'ConvexShape.indices',
      );
    }
  }

  @override
  bool fitsExtentBounds(double minExtent, double maxExtent) {
    if (vertices.length < 12 || vertices.length % 3 != 0) return false;
    var minX = vertices[0], maxX = minX;
    var minY = vertices[1], maxY = minY;
    var minZ = vertices[2], maxZ = minZ;
    for (var i = 3; i < vertices.length; i += 3) {
      final x = vertices[i], y = vertices[i + 1], z = vertices[i + 2];
      if (!x.isFinite || !y.isFinite || !z.isFinite) return false;
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
      if (z < minZ) minZ = z;
      if (z > maxZ) maxZ = z;
    }
    final hx = (maxX - minX) * 0.5;
    final hy = (maxY - minY) * 0.5;
    final hz = (maxZ - minZ) * 0.5;
    return hx >= minExtent &&
        hx <= maxExtent &&
        hy >= minExtent &&
        hy <= maxExtent &&
        hz >= minExtent &&
        hz <= maxExtent;
  }
}

/// Rigid body template spawnable by name via `physics.spawnPrefab`.
final class PhysicsPrefab {
  const PhysicsPrefab({
    required this.shape,
    this.motion = BodyMotion.dynamic,
    this.mass = 1.0,
    this.restitution = 0.3,
    this.friction = 0.5,
    this.lockRotation = false,
    this.maxSpeed = 25.0,
    this.maxForce = 2000.0,
    this.maxImpulse = 500.0,
    this.maxPerPlayer = 1,
  });

  /// Creates an immovable prefab template (such as player-placed walls or
  /// ramps) whose bodies stay fixed in place and ignore forces.
  const PhysicsPrefab.fixed({
    required this.shape,
    this.restitution = 0.3,
    this.friction = 0.5,
    this.maxPerPlayer = 1,
  }) : motion = BodyMotion.fixed,
       mass = 1.0,
       lockRotation = true,
       maxSpeed = 1.0,
       maxForce = 1.0,
       maxImpulse = 1.0;

  final PhysicsBodyShape shape;
  final BodyMotion motion;
  final double mass;
  final double restitution;
  final double friction;
  final bool lockRotation;
  final double maxSpeed;
  final double maxForce;
  final double maxImpulse;
  final int maxPerPlayer;

  bool get isFixed => motion == BodyMotion.fixed;

  void validate() {
    shape.validate();
    if (isFixed) {
      _checkSurfaceMaterial(restitution: restitution, friction: friction);
    } else {
      _checkBodyMaterial(mass: mass, restitution: restitution, friction: friction);
      if (!maxSpeed.isFinite || maxSpeed < 0.01 || maxSpeed > 200.0) {
        throw const FormatException('PhysicsPrefab.maxSpeed must be 0.01..200.0');
      }
      if (!maxForce.isFinite || maxForce < 0.01 || maxForce > 100000.0) {
        throw const FormatException('PhysicsPrefab.maxForce must be 0.01..100000.0');
      }
      if (!maxImpulse.isFinite || maxImpulse < 0.01 || maxImpulse > 10000.0) {
        throw const FormatException(
          'PhysicsPrefab.maxImpulse must be 0.01..10000.0',
        );
      }
    }
    if (maxPerPlayer < 0 || maxPerPlayer > 64) {
      throw const FormatException('PhysicsPrefab.maxPerPlayer must be 0..64');
    }
  }
}

/// Deterministic periodic motion profile for a baked [PhysicsKinematic] body.
sealed class KinematicMotion {
  const KinematicMotion();

  /// Smooth or constant-speed oscillation between `position` and `position + offset`.
  const factory KinematicMotion.linear({
    required Vec3 offset,
    required double period,
    double phase,
    KinematicCurve curve,
  }) = LinearKinematicMotion;

  /// Continuous rotation around [axis] (and optional world-space [pivot]).
  const factory KinematicMotion.spin({
    required Vec3 axis,
    required double period,
    Vec3? pivot,
    double phase,
  }) = SpinKinematicMotion;

  /// Pendulum swing around world-space [pivot] on [axis] by `+/- maxAngle` radians.
  const factory KinematicMotion.pendulum({
    required Vec3 pivot,
    required Vec3 axis,
    required double maxAngle,
    required double period,
    double phase,
  }) = PendulumKinematicMotion;

  KinematicMotionKind get kind;

  void validate();

  /// Analytic world-space pose at scene time [seconds] (`seconds >= 0`).
  ({Vec3 position, Quat rotation}) poseAt(
    double seconds,
    Vec3 basePosition,
    Quat baseRotation,
  );

  Map<String, Object> toJson() {
    validate();
    return switch (this) {
      LinearKinematicMotion(:final offset, :final period, :final phase, :final curve) =>
        {
          'kind': KinematicMotionKind.linear.wireValue,
          'offset': offset.toJson(),
          'period': period,
          if (phase != 0.0) 'phase': phase,
          if (curve != KinematicCurve.sine) 'curve': curve.wireValue,
        },
      SpinKinematicMotion(:final axis, :final period, :final pivot, :final phase) =>
        {
          'kind': KinematicMotionKind.spin.wireValue,
          'axis': axis.toJson(),
          'period': period,
          if (pivot != null) 'pivot': pivot.toJson(),
          if (phase != 0.0) 'phase': phase,
        },
      PendulumKinematicMotion(:final pivot, :final axis, :final maxAngle, :final period, :final phase) =>
        {
          'kind': KinematicMotionKind.pendulum.wireValue,
          'pivot': pivot.toJson(),
          'axis': axis.toJson(),
          'maxAngle': maxAngle,
          'period': period,
          if (phase != 0.0) 'phase': phase,
        },
    };
  }

  static KinematicMotion fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('KinematicMotion must be an object');
    }
    final json = Map<String, Object?>.from(raw);
    final motion = switch (KinematicMotionKind.fromWire(json['kind'])) {
      KinematicMotionKind.linear => LinearKinematicMotion(
        offset: Vec3.fromJson(json['offset']),
        period: _reqDouble(json, 'period', 'LinearKinematicMotion'),
        phase: _optDouble(json, 'phase', 'LinearKinematicMotion') ?? 0.0,
        curve: json['curve'] == null
            ? KinematicCurve.sine
            : KinematicCurve.fromWire(json['curve']),
      ),
      KinematicMotionKind.spin => SpinKinematicMotion(
        axis: Vec3.fromJson(json['axis']),
        period: _reqDouble(json, 'period', 'SpinKinematicMotion'),
        pivot: json['pivot'] == null ? null : Vec3.fromJson(json['pivot']),
        phase: _optDouble(json, 'phase', 'SpinKinematicMotion') ?? 0.0,
      ),
      KinematicMotionKind.pendulum => PendulumKinematicMotion(
        pivot: Vec3.fromJson(json['pivot']),
        axis: Vec3.fromJson(json['axis']),
        maxAngle: _reqDouble(json, 'maxAngle', 'PendulumKinematicMotion'),
        period: _reqDouble(json, 'period', 'PendulumKinematicMotion'),
        phase: _optDouble(json, 'phase', 'PendulumKinematicMotion') ?? 0.0,
      ),
    };
    motion.validate();
    return motion;
  }
}

final class LinearKinematicMotion extends KinematicMotion {
  const LinearKinematicMotion({
    required this.offset,
    required this.period,
    this.phase = 0.0,
    this.curve = KinematicCurve.sine,
  });

  final Vec3 offset;
  final double period;
  final double phase;
  final KinematicCurve curve;

  @override
  KinematicMotionKind get kind => KinematicMotionKind.linear;

  @override
  void validate() {
    offset.requireFinite('LinearKinematicMotion.offset');
    if (offset.x.abs() > 5000.0 ||
        offset.y.abs() > 5000.0 ||
        offset.z.abs() > 5000.0 ||
        offset.length < 0.001 ||
        offset.length > 5000.0) {
      throw const FormatException(
        'LinearKinematicMotion.offset length must be 0.001..5000.0',
      );
    }
    _checkMotionTiming(period: period, phase: phase, context: 'LinearKinematicMotion');
  }

  @override
  ({Vec3 position, Quat rotation}) poseAt(
    double seconds,
    Vec3 basePosition,
    Quat baseRotation,
  ) {
    final u = _unitCycle(seconds, period, phase);
    final s = switch (curve) {
      KinematicCurve.sine => 0.5 - 0.5 * math.cos(2.0 * math.pi * u),
      KinematicCurve.triangle => u < 0.5 ? u * 2.0 : 2.0 - u * 2.0,
    };
    return (position: basePosition + offset * s, rotation: baseRotation);
  }
}

final class SpinKinematicMotion extends KinematicMotion {
  const SpinKinematicMotion({
    required this.axis,
    required this.period,
    this.pivot,
    this.phase = 0.0,
  });

  final Vec3 axis;
  final double period;
  final Vec3? pivot;
  final double phase;

  @override
  KinematicMotionKind get kind => KinematicMotionKind.spin;

  @override
  void validate() {
    axis.normalized('SpinKinematicMotion.axis');
    pivot?.requireFinite('SpinKinematicMotion.pivot');
    _checkMotionTiming(period: period, phase: phase, context: 'SpinKinematicMotion');
  }

  @override
  ({Vec3 position, Quat rotation}) poseAt(
    double seconds,
    Vec3 basePosition,
    Quat baseRotation,
  ) {
    final u = _unitCycle(seconds, period, phase);
    final q = Quat.axisAngle(axis, 2.0 * math.pi * u);
    final center = pivot ?? basePosition;
    return (
      position: center + q.rotate(basePosition - center),
      rotation: (q * baseRotation).normalized('SpinKinematicMotion.rotation'),
    );
  }
}

final class PendulumKinematicMotion extends KinematicMotion {
  const PendulumKinematicMotion({
    required this.pivot,
    required this.axis,
    required this.maxAngle,
    required this.period,
    this.phase = 0.0,
  });

  final Vec3 pivot;
  final Vec3 axis;
  final double maxAngle;
  final double period;
  final double phase;

  @override
  KinematicMotionKind get kind => KinematicMotionKind.pendulum;

  @override
  void validate() {
    pivot.requireFinite('PendulumKinematicMotion.pivot');
    axis.normalized('PendulumKinematicMotion.axis');
    if (!maxAngle.isFinite || maxAngle < 0.01 || maxAngle > math.pi) {
      throw const FormatException(
        'PendulumKinematicMotion.maxAngle must be 0.01..pi',
      );
    }
    _checkMotionTiming(
      period: period,
      phase: phase,
      context: 'PendulumKinematicMotion',
    );
  }

  @override
  ({Vec3 position, Quat rotation}) poseAt(
    double seconds,
    Vec3 basePosition,
    Quat baseRotation,
  ) {
    final u = _unitCycle(seconds, period, phase);
    final angle = maxAngle * math.sin(2.0 * math.pi * u);
    final q = Quat.axisAngle(axis, angle);
    return (
      position: pivot + q.rotate(basePosition - pivot),
      rotation: (q * baseRotation).normalized('PendulumKinematicMotion.rotation'),
    );
  }
}

/// Moving kinematic Baked Object (elevator, rotating hazard, pendulum).
final class PhysicsKinematic {
  const PhysicsKinematic({
    required this.id,
    required this.shape,
    required this.position,
    required this.motion,
    this.rotation = Quat.identity,
    this.friction = 0.5,
    this.restitution = 0.3,
    this.collision = CollisionKind.contact,
  });

  final String id;
  final PhysicsBodyShape shape;
  final Vec3 position;
  final Quat rotation;
  final KinematicMotion motion;
  final double friction;
  final double restitution;
  final CollisionKind collision;

  bool get isTrigger => collision == CollisionKind.trigger;

  void validate() {
    _requireValidId(id, 'PhysicsKinematic.id');
    shape.validate();
    position.requireFinite('PhysicsKinematic.position');
    rotation.normalized('PhysicsKinematic.rotation');
    motion.validate();
    _checkSurfaceMaterial(restitution: restitution, friction: friction);
  }
}

/// Static world geometry collider or trigger volume declared in a [PhysicsScene].
sealed class PhysicsStaticCollider {
  const PhysicsStaticCollider({
    required this.id,
    this.collision = CollisionKind.contact,
    this.friction = 0.5,
    this.restitution = 0.3,
  });

  final String id;
  final CollisionKind collision;
  final double friction;
  final double restitution;

  ColliderShapeKind get kind;
  bool get isTrigger => collision == CollisionKind.trigger;
  int get triangleCount => 0;

  void validate() {
    _requireValidId(id, 'PhysicsStaticCollider.id');
    _checkSurfaceMaterial(restitution: restitution, friction: friction);
  }
}

final class StaticBox extends PhysicsStaticCollider {
  const StaticBox({
    required super.id,
    required this.center,
    required this.halfExtents,
    super.collision = CollisionKind.contact,
    super.friction = 0.5,
    super.restitution = 0.3,
  });

  final Vec3 center;
  final Vec3 halfExtents;

  @override
  ColliderShapeKind get kind => ColliderShapeKind.box;

  @override
  void validate() {
    super.validate();
    center.requireFinite('StaticBox.center');
    halfExtents.requireFinite('StaticBox.halfExtents');
    if (halfExtents.x < 0.01 ||
        halfExtents.x > 5000.0 ||
        halfExtents.y < 0.01 ||
        halfExtents.y > 5000.0 ||
        halfExtents.z < 0.01 ||
        halfExtents.z > 5000.0) {
      throw const FormatException('StaticBox.halfExtents must be positive');
    }
  }
}

final class StaticSphere extends PhysicsStaticCollider {
  const StaticSphere({
    required super.id,
    required this.center,
    required this.radius,
    super.collision = CollisionKind.contact,
    super.friction = 0.5,
    super.restitution = 0.3,
  });

  final Vec3 center;
  final double radius;

  @override
  ColliderShapeKind get kind => ColliderShapeKind.sphere;

  @override
  void validate() {
    super.validate();
    center.requireFinite('StaticSphere.center');
    if (!radius.isFinite || radius < 0.01 || radius > 5000.0) {
      throw const FormatException('StaticSphere.radius must be positive');
    }
  }
}

final class StaticCapsule extends PhysicsStaticCollider {
  const StaticCapsule({
    required super.id,
    required this.base,
    required this.top,
    required this.radius,
    super.collision = CollisionKind.contact,
    super.friction = 0.5,
    super.restitution = 0.3,
  });

  final Vec3 base;
  final Vec3 top;
  final double radius;

  @override
  ColliderShapeKind get kind => ColliderShapeKind.capsule;

  @override
  void validate() {
    super.validate();
    base.requireFinite('StaticCapsule.base');
    top.requireFinite('StaticCapsule.top');
    if (!radius.isFinite || radius < 0.01 || radius > 5000.0) {
      throw const FormatException('StaticCapsule.radius must be positive');
    }
  }
}

final class StaticTrimesh extends PhysicsStaticCollider {
  StaticTrimesh({
    required super.id,
    required this.vertices,
    required this.indices,
    this.position = Vec3.zero,
    super.collision = CollisionKind.contact,
    super.friction = 0.5,
    super.restitution = 0.3,
  });

  final Float32List vertices;
  final Uint32List indices;
  final Vec3 position;

  @override
  ColliderShapeKind get kind => ColliderShapeKind.trimesh;

  @override
  int get triangleCount => indices.length ~/ 3;

  @override
  void validate() {
    super.validate();
    position.requireFinite('StaticTrimesh.position');
    _validateVertices(vertices, minFloats: 9, context: 'StaticTrimesh.vertices');
    _validateIndices(
      indices,
      vertexCount: vertices.length ~/ 3,
      context: 'StaticTrimesh.indices',
    );
  }
}

final class StaticConvex extends PhysicsStaticCollider {
  StaticConvex({
    required super.id,
    required this.vertices,
    this.indices,
    this.position = Vec3.zero,
    super.collision = CollisionKind.contact,
    super.friction = 0.5,
    super.restitution = 0.3,
  });

  final Float32List vertices;
  final Uint32List? indices;
  final Vec3 position;

  @override
  ColliderShapeKind get kind => ColliderShapeKind.convex;

  @override
  int get triangleCount {
    if (indices != null) return indices!.length ~/ 3;
    return vertices.length ~/ 9;
  }

  @override
  void validate() {
    super.validate();
    position.requireFinite('StaticConvex.position');
    _validateVertices(vertices, minFloats: 12, context: 'StaticConvex.vertices');
    if (indices != null) {
      _validateIndices(
        indices!,
        vertexCount: vertices.length ~/ 3,
        context: 'StaticConvex.indices',
      );
    }
  }
}

/// Terrain heightfield collider in a [PhysicsScene].
final class PhysicsHeightfield {
  const PhysicsHeightfield({
    required this.cellsX,
    required this.cellsZ,
    required this.cellSize,
    required this.heights,
    this.friction = 0.5,
    this.restitution = 0.3,
  });

  final int cellsX;
  final int cellsZ;
  final double cellSize;
  final Float32List heights;
  final double friction;
  final double restitution;

  void validate() {
    if (cellsX < 1 ||
        cellsZ < 1 ||
        cellsX >= PhysicsScene.maxHeightfieldSide ||
        cellsZ >= PhysicsScene.maxHeightfieldSide) {
      throw const FormatException('Heightfield cell counts must be 1..64');
    }
    if (!cellSize.isFinite || cellSize <= 0 || cellSize > 1000) {
      throw const FormatException('Heightfield cellSize must be positive');
    }
    final expected = (cellsX + 1) * (cellsZ + 1);
    if (heights.length != expected || heights.any((h) => !h.isFinite)) {
      throw FormatException('Heightfield heights must have $expected finite floats');
    }
    _checkSurfaceMaterial(restitution: restitution, friction: friction);
  }
}

/// Dynamic rigid body present in a [PhysicsScene] on tick 0.
final class PhysicsBody {
  const PhysicsBody({
    required this.id,
    required this.shape,
    required this.position,
    this.mass = 1.0,
    this.restitution = 0.3,
    this.friction = 0.5,
    this.lockRotation = false,
    this.control = const BodyControl.none(),
    this.maxSpeed,
    this.maxForce,
    this.maxImpulse,
    this.velocity,
    this.impulse,
    this.despawnOnLeave = false,
  });

  final String id;
  final PhysicsBodyShape shape;
  final Vec3 position;
  final double mass;
  final double restitution;
  final double friction;
  final bool lockRotation;
  final BodyControl control;
  final double? maxSpeed;
  final double? maxForce;
  final double? maxImpulse;
  final Vec3? velocity;
  final Vec3? impulse;
  final bool despawnOnLeave;

  void validate() {
    _requireValidId(id, 'PhysicsBody.id');
    shape.validate();
    position.requireFinite('PhysicsBody.position');
    _checkBodyMaterial(mass: mass, restitution: restitution, friction: friction);
    control.validate();
    if (maxSpeed != null &&
        (!maxSpeed!.isFinite || maxSpeed! < 0.01 || maxSpeed! > 200.0)) {
      throw const FormatException('PhysicsBody.maxSpeed must be 0.01..200.0');
    }
    if (maxForce != null &&
        (!maxForce!.isFinite || maxForce! < 0.01 || maxForce! > 100000.0)) {
      throw const FormatException('PhysicsBody.maxForce must be 0.01..100000.0');
    }
    if (maxImpulse != null &&
        (!maxImpulse!.isFinite || maxImpulse! < 0.01 || maxImpulse! > 10000.0)) {
      throw const FormatException('PhysicsBody.maxImpulse must be 0.01..10000.0');
    }
    velocity?.requireFinite('PhysicsBody.velocity');
    impulse?.requireFinite('PhysicsBody.impulse');
  }
}

/// Typed 3D physics scene serialized to/from binary `.dphys` (`DPHY` v1).
final class PhysicsScene {
  const PhysicsScene({
    this.gravity = Vec3.earthGravity,
    this.customBodies = CustomBodyRules.disabled,
    this.prefabs = const {},
    this.colliders = const [],
    this.kinematics = const [],
    this.heightfield,
    this.bodies = const [],
  });

  static const int formatVersion = 1;
  static const int maxSceneBytes = 4 * 1024 * 1024;
  static const int maxColliders = 256;
  static const int maxKinematics = 32;
  static const int maxBodies = 64;
  static const int maxPrefabs = 16;
  static const int maxHeightfieldSide = 65;
  static const int maxMeshTriangles = 65536;

  final Vec3 gravity;
  final CustomBodyRules customBodies;
  final Map<String, PhysicsPrefab> prefabs;
  final List<PhysicsStaticCollider> colliders;
  final List<PhysicsKinematic> kinematics;
  final PhysicsHeightfield? heightfield;
  final List<PhysicsBody> bodies;

  void validate() {
    gravity.requireFinite('PhysicsScene.gravity');
    if (gravity.x.abs() > 50 ||
        gravity.y.abs() > 50 ||
        gravity.z.abs() > 50) {
      throw const FormatException('PhysicsScene.gravity axes must be -50..50');
    }
    customBodies.validate();
    if (prefabs.length > maxPrefabs) {
      throw const FormatException('Too many prefabs in PhysicsScene');
    }
    if (colliders.length > maxColliders) {
      throw const FormatException('Too many colliders in PhysicsScene');
    }
    if (kinematics.length > maxKinematics) {
      throw const FormatException('Too many kinematics in PhysicsScene');
    }
    if (kinematics.length + bodies.length > maxBodies) {
      throw const FormatException('Too many bodies and kinematics in PhysicsScene');
    }

    var totalTriangles = 0;
    final colliderIds = <String>{};
    for (final c in colliders) {
      c.validate();
      if (!colliderIds.add(c.id)) {
        throw FormatException('Duplicate static collider id: ${c.id}');
      }
      totalTriangles += c.triangleCount;
    }

    for (final entry in prefabs.entries) {
      _requireValidId(entry.key, 'PhysicsScene.prefabs key');
      entry.value.validate();
      totalTriangles += entry.value.shape.triangleCount;
    }

    heightfield?.validate();

    final movingIds = <String>{};
    for (final k in kinematics) {
      k.validate();
      if (colliderIds.contains(k.id) || !movingIds.add(k.id)) {
        throw FormatException('Duplicate scene object id: ${k.id}');
      }
      totalTriangles += k.shape.triangleCount;
    }

    for (final b in bodies) {
      b.validate();
      if (colliderIds.contains(b.id) || movingIds.contains(b.id)) {
        throw FormatException('Duplicate scene object id: ${b.id}');
      }
      movingIds.add(b.id);
      totalTriangles += b.shape.triangleCount;
    }

    if (totalTriangles > maxMeshTriangles) {
      throw const FormatException(
        'PhysicsScene exceeds maximum mesh triangle budget',
      );
    }
  }

  /// Encodes this scene into the `.dphys` binary envelope (`DPHY` v1).
  Uint8List toBytes() {
    validate();
    final bin = _BinWriter();

    Map<String, Object> encodeBodyShape(PhysicsBodyShape shape) =>
        switch (shape) {
          SphereShape(:final radius) => {
            'kind': BodyShapeKind.sphere.wireValue,
            'radius': radius,
          },
          BoxShape(:final halfExtents) => {
            'kind': BodyShapeKind.box.wireValue,
            'halfExtents': halfExtents.toJson(),
          },
          CapsuleShape(:final radius, :final height) => {
            'kind': BodyShapeKind.capsule.wireValue,
            'radius': radius,
            'height': height,
          },
          ConvexShape(:final vertices, :final indices) => {
            'kind': BodyShapeKind.convex.wireValue,
            'vertices': bin.writeFloat32(vertices),
            if (indices != null) 'indices': bin.writeUint32(indices),
          },
        };

    Map<String, Object> encodeCollider(PhysicsStaticCollider collider) =>
        switch (collider) {
          StaticBox(:final id, :final center, :final halfExtents, :final collision, :final friction, :final restitution) =>
            {
              'kind': ColliderShapeKind.box.wireValue,
              'id': id,
              'center': center.toJson(),
              'halfExtents': halfExtents.toJson(),
              if (collision != CollisionKind.contact)
                'collision': collision.wireValue,
              if (friction != 0.5) 'friction': friction,
              if (restitution != 0.3) 'restitution': restitution,
            },
          StaticSphere(:final id, :final center, :final radius, :final collision, :final friction, :final restitution) =>
            {
              'kind': ColliderShapeKind.sphere.wireValue,
              'id': id,
              'center': center.toJson(),
              'radius': radius,
              if (collision != CollisionKind.contact)
                'collision': collision.wireValue,
              if (friction != 0.5) 'friction': friction,
              if (restitution != 0.3) 'restitution': restitution,
            },
          StaticCapsule(:final id, :final base, :final top, :final radius, :final collision, :final friction, :final restitution) =>
            {
              'kind': ColliderShapeKind.capsule.wireValue,
              'id': id,
              'base': base.toJson(),
              'top': top.toJson(),
              'radius': radius,
              if (collision != CollisionKind.contact)
                'collision': collision.wireValue,
              if (friction != 0.5) 'friction': friction,
              if (restitution != 0.3) 'restitution': restitution,
            },
          StaticTrimesh(:final id, :final vertices, :final indices, :final position, :final collision, :final friction, :final restitution) =>
            {
              'kind': ColliderShapeKind.trimesh.wireValue,
              'id': id,
              'vertices': bin.writeFloat32(vertices),
              'indices': bin.writeUint32(indices),
              if (position != Vec3.zero) 'position': position.toJson(),
              if (collision != CollisionKind.contact)
                'collision': collision.wireValue,
              if (friction != 0.5) 'friction': friction,
              if (restitution != 0.3) 'restitution': restitution,
            },
          StaticConvex(:final id, :final vertices, :final indices, :final position, :final collision, :final friction, :final restitution) =>
            {
              'kind': ColliderShapeKind.convex.wireValue,
              'id': id,
              'vertices': bin.writeFloat32(vertices),
              if (indices != null) 'indices': bin.writeUint32(indices),
              if (position != Vec3.zero) 'position': position.toJson(),
              if (collision != CollisionKind.contact)
                'collision': collision.wireValue,
              if (friction != 0.5) 'friction': friction,
              if (restitution != 0.3) 'restitution': restitution,
            },
        };

    final meta = <String, Object>{
      'gravity': gravity.toJson(),
      'customBodies': customBodies.toJson(),
      if (prefabs.isNotEmpty)
        'prefabs': {
          for (final entry in prefabs.entries)
            entry.key: {
              'shape': encodeBodyShape(entry.value.shape),
              if (entry.value.motion != BodyMotion.dynamic)
                'motion': entry.value.motion.wireValue,
              'mass': entry.value.mass,
              'restitution': entry.value.restitution,
              'friction': entry.value.friction,
              if (entry.value.lockRotation) 'lockRotation': true,
              'maxSpeed': entry.value.maxSpeed,
              'maxForce': entry.value.maxForce,
              'maxImpulse': entry.value.maxImpulse,
              'maxPerPlayer': entry.value.maxPerPlayer,
            },
        },
      if (colliders.isNotEmpty)
        'colliders': [for (final c in colliders) encodeCollider(c)],
      if (kinematics.isNotEmpty)
        'kinematics': [
          for (final k in kinematics)
            {
              'id': k.id,
              'shape': encodeBodyShape(k.shape),
              'position': k.position.toJson(),
              if (k.rotation != Quat.identity) 'rotation': k.rotation.toJson(),
              'motion': k.motion.toJson(),
              if (k.friction != 0.5) 'friction': k.friction,
              if (k.restitution != 0.3) 'restitution': k.restitution,
              if (k.collision != CollisionKind.contact)
                'collision': k.collision.wireValue,
            },
        ],
      if (heightfield != null)
        'heightfield': {
          'cellsX': heightfield!.cellsX,
          'cellsZ': heightfield!.cellsZ,
          'cellSize': heightfield!.cellSize,
          'heights': bin.writeFloat32(heightfield!.heights),
          if (heightfield!.friction != 0.5) 'friction': heightfield!.friction,
          if (heightfield!.restitution != 0.3)
            'restitution': heightfield!.restitution,
        },
      if (bodies.isNotEmpty)
        'bodies': [
          for (final b in bodies)
            {
              'id': b.id,
              'shape': encodeBodyShape(b.shape),
              'position': b.position.toJson(),
              'mass': b.mass,
              'restitution': b.restitution,
              'friction': b.friction,
              if (b.lockRotation) 'lockRotation': true,
              'control': b.control.toJson(),
              'maxSpeed': ?b.maxSpeed,
              'maxForce': ?b.maxForce,
              'maxImpulse': ?b.maxImpulse,
              if (b.velocity != null) 'velocity': b.velocity!.toJson(),
              if (b.impulse != null) 'impulse': b.impulse!.toJson(),
              if (b.despawnOnLeave) 'despawnOnLeave': true,
            },
        ],
    };

    final jsonBytes = utf8.encode(jsonEncode(meta));
    final jsonLen = jsonBytes.length;
    final paddedJsonLen = (jsonLen + 3) & ~3;
    final binBytes = bin.takeBytes();
    final binLen = binBytes.length;
    final total = 16 + paddedJsonLen + binLen;
    if (total > maxSceneBytes) {
      throw const FormatException('Encoded .dphys scene exceeds 4 MiB limit');
    }

    final out = Uint8List(total);
    final header = ByteData.sublistView(out, 0, 16);
    out[0] = 0x44; // 'D'
    out[1] = 0x50; // 'P'
    out[2] = 0x48; // 'H'
    out[3] = 0x59; // 'Y'
    header.setUint32(4, formatVersion, Endian.little);
    header.setUint32(8, jsonLen, Endian.little);
    header.setUint32(12, binLen, Endian.little);
    out.setRange(16, 16 + jsonLen, jsonBytes);
    for (var i = 16 + jsonLen; i < 16 + paddedJsonLen; i++) {
      out[i] = 0x20;
    }
    out.setRange(16 + paddedJsonLen, total, binBytes);
    return out;
  }

  /// Decodes and validates a `.dphys` binary envelope (`DPHY` v1).
  static PhysicsScene fromBytes(Uint8List bytes) {
    if (bytes.length < 16 || bytes.length > maxSceneBytes) {
      throw const FormatException('Invalid .dphys scene size');
    }
    if (bytes[0] != 0x44 ||
        bytes[1] != 0x50 ||
        bytes[2] != 0x48 ||
        bytes[3] != 0x59) {
      throw const FormatException('Invalid .dphys header magic');
    }
    final header = ByteData.sublistView(bytes, 0, 16);
    final version = header.getUint32(4, Endian.little);
    if (version != formatVersion) {
      throw FormatException('Unsupported .dphys version: $version');
    }
    final jsonLen = header.getUint32(8, Endian.little);
    final binLen = header.getUint32(12, Endian.little);
    final paddedJsonLen = (jsonLen + 3) & ~3;
    if (jsonLen <= 0 ||
        paddedJsonLen < jsonLen ||
        16 + paddedJsonLen + binLen != bytes.length ||
        (binLen & 3) != 0) {
      throw const FormatException('Corrupt .dphys chunk lengths');
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes.sublist(16, 16 + jsonLen)));
    } on FormatException {
      throw const FormatException('Corrupt .dphys JSON metadata');
    }
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Invalid .dphys JSON metadata object');
    }

    final bin = _BinReader(
      Uint8List.sublistView(bytes, 16 + paddedJsonLen, bytes.length),
    );

    PhysicsBodyShape decodeBodyShape(Object? raw) {
      if (raw is! Map) {
        throw const FormatException('Body shape must be an object');
      }
      final map = Map<String, Object?>.from(raw);
      return switch (BodyShapeKind.fromWire(map['kind'])) {
        BodyShapeKind.sphere => SphereShape(
          radius: _reqDouble(map, 'radius', 'SphereShape'),
        ),
        BodyShapeKind.box => BoxShape(
          halfExtents: Vec3.fromJson(map['halfExtents']),
        ),
        BodyShapeKind.capsule => CapsuleShape(
          radius: _reqDouble(map, 'radius', 'CapsuleShape'),
          height: _reqDouble(map, 'height', 'CapsuleShape'),
        ),
        BodyShapeKind.convex => ConvexShape(
          vertices: bin.readFloat32(map['vertices'], 'ConvexShape.vertices'),
          indices: map['indices'] == null
              ? null
              : bin.readUint32(map['indices'], 'ConvexShape.indices'),
        ),
      };
    }

    PhysicsStaticCollider decodeCollider(Object? raw) {
      if (raw is! Map) {
        throw const FormatException('Collider must be an object');
      }
      final map = Map<String, Object?>.from(raw);
      final id = _reqString(map['id'], 'Collider.id');
      final collision = map['collision'] == null
          ? CollisionKind.contact
          : CollisionKind.fromWire(map['collision']);
      final friction = _optDouble(map, 'friction', 'Collider') ?? 0.5;
      final restitution = _optDouble(map, 'restitution', 'Collider') ?? 0.3;
      return switch (ColliderShapeKind.fromWire(map['kind'])) {
        ColliderShapeKind.box => StaticBox(
          id: id,
          center: Vec3.fromJson(map['center']),
          halfExtents: Vec3.fromJson(map['halfExtents']),
          collision: collision,
          friction: friction,
          restitution: restitution,
        ),
        ColliderShapeKind.sphere => StaticSphere(
          id: id,
          center: Vec3.fromJson(map['center']),
          radius: _reqDouble(map, 'radius', 'StaticSphere'),
          collision: collision,
          friction: friction,
          restitution: restitution,
        ),
        ColliderShapeKind.capsule => StaticCapsule(
          id: id,
          base: Vec3.fromJson(map['base']),
          top: Vec3.fromJson(map['top']),
          radius: _reqDouble(map, 'radius', 'StaticCapsule'),
          collision: collision,
          friction: friction,
          restitution: restitution,
        ),
        ColliderShapeKind.trimesh => StaticTrimesh(
          id: id,
          vertices: bin.readFloat32(map['vertices'], 'StaticTrimesh.vertices'),
          indices: bin.readUint32(map['indices'], 'StaticTrimesh.indices'),
          position: map['position'] == null
              ? Vec3.zero
              : Vec3.fromJson(map['position']),
          collision: collision,
          friction: friction,
          restitution: restitution,
        ),
        ColliderShapeKind.convex => StaticConvex(
          id: id,
          vertices: bin.readFloat32(map['vertices'], 'StaticConvex.vertices'),
          indices: map['indices'] == null
              ? null
              : bin.readUint32(map['indices'], 'StaticConvex.indices'),
          position: map['position'] == null
              ? Vec3.zero
              : Vec3.fromJson(map['position']),
          collision: collision,
          friction: friction,
          restitution: restitution,
        ),
      };
    }

    final gravity = decoded['gravity'] == null
        ? Vec3.earthGravity
        : Vec3.fromJson(decoded['gravity']);

    final rawCustomBodies = decoded['customBodies'];
    final customBodies = rawCustomBodies == null
        ? CustomBodyRules.disabled
        : (rawCustomBodies is Map
              ? CustomBodyRules.fromJson(Map<String, Object?>.from(rawCustomBodies))
              : throw const FormatException('customBodies must be an object'));

    final prefabs = <String, PhysicsPrefab>{};
    final rawPrefabs = decoded['prefabs'];
    if (rawPrefabs != null) {
      if (rawPrefabs is! Map) {
        throw const FormatException('prefabs must be an object');
      }
      if (rawPrefabs.length > maxPrefabs) {
        throw const FormatException('Too many prefabs in .dphys scene');
      }
      for (final entry in rawPrefabs.entries) {
        final name = _reqString(entry.key, 'prefab name');
        if (entry.value is! Map) {
          throw const FormatException('Each prefab must be an object');
        }
        final map = Map<String, Object?>.from(entry.value as Map);
        final rawMax = map['maxPerPlayer'];
        if (rawMax != null && rawMax is! int) {
          throw const FormatException('PhysicsPrefab.maxPerPlayer must be int');
        }
        prefabs[name] = PhysicsPrefab(
          shape: decodeBodyShape(map['shape']),
          motion: map['motion'] == null
              ? BodyMotion.dynamic
              : BodyMotion.fromWire(map['motion']),
          mass: _optDouble(map, 'mass', 'PhysicsPrefab') ?? 1.0,
          restitution: _optDouble(map, 'restitution', 'PhysicsPrefab') ?? 0.3,
          friction: _optDouble(map, 'friction', 'PhysicsPrefab') ?? 0.5,
          lockRotation: _optBool(map, 'lockRotation', 'PhysicsPrefab') ?? false,
          maxSpeed: _optDouble(map, 'maxSpeed', 'PhysicsPrefab') ?? 25.0,
          maxForce: _optDouble(map, 'maxForce', 'PhysicsPrefab') ?? 2000.0,
          maxImpulse: _optDouble(map, 'maxImpulse', 'PhysicsPrefab') ?? 500.0,
          maxPerPlayer: (rawMax as int?) ?? 1,
        );
      }
    }

    final colliders = <PhysicsStaticCollider>[];
    final rawColliders = decoded['colliders'];
    if (rawColliders != null) {
      if (rawColliders is! List || rawColliders.length > maxColliders) {
        throw const FormatException('Invalid colliders array in .dphys scene');
      }
      for (final item in rawColliders) {
        colliders.add(decodeCollider(item));
      }
    }

    final kinematics = <PhysicsKinematic>[];
    final rawKinematics = decoded['kinematics'];
    if (rawKinematics != null) {
      if (rawKinematics is! List || rawKinematics.length > maxKinematics) {
        throw const FormatException('Invalid kinematics array in .dphys scene');
      }
      for (final item in rawKinematics) {
        if (item is! Map) {
          throw const FormatException('Each kinematic body must be an object');
        }
        final map = Map<String, Object?>.from(item);
        kinematics.add(
          PhysicsKinematic(
            id: _reqString(map['id'], 'PhysicsKinematic.id'),
            shape: decodeBodyShape(map['shape']),
            position: Vec3.fromJson(map['position']),
            rotation: map['rotation'] == null
                ? Quat.identity
                : Quat.fromJson(map['rotation']),
            motion: KinematicMotion.fromJson(map['motion']),
            friction: _optDouble(map, 'friction', 'PhysicsKinematic') ?? 0.5,
            restitution:
                _optDouble(map, 'restitution', 'PhysicsKinematic') ?? 0.3,
            collision: map['collision'] == null
                ? CollisionKind.contact
                : CollisionKind.fromWire(map['collision']),
          ),
        );
      }
    }

    PhysicsHeightfield? heightfield;
    final rawHeightfield = decoded['heightfield'];
    if (rawHeightfield != null) {
      if (rawHeightfield is! Map) {
        throw const FormatException('heightfield must be an object');
      }
      final map = Map<String, Object?>.from(rawHeightfield);
      final cx = map['cellsX'];
      final cz = map['cellsZ'];
      if (cx is! int || cz is! int) {
        throw const FormatException('heightfield cellsX/cellsZ must be int');
      }
      heightfield = PhysicsHeightfield(
        cellsX: cx,
        cellsZ: cz,
        cellSize: _reqDouble(map, 'cellSize', 'PhysicsHeightfield'),
        heights: bin.readFloat32(map['heights'], 'PhysicsHeightfield.heights'),
        friction: _optDouble(map, 'friction', 'PhysicsHeightfield') ?? 0.5,
        restitution: _optDouble(map, 'restitution', 'PhysicsHeightfield') ?? 0.3,
      );
    }

    final bodies = <PhysicsBody>[];
    final rawBodies = decoded['bodies'];
    if (rawBodies != null) {
      if (rawBodies is! List || rawBodies.length > maxBodies) {
        throw const FormatException('Invalid bodies array in .dphys scene');
      }
      for (final item in rawBodies) {
        if (item is! Map) {
          throw const FormatException('Each body must be an object');
        }
        final map = Map<String, Object?>.from(item);
        bodies.add(
          PhysicsBody(
            id: _reqString(map['id'], 'PhysicsBody.id'),
            shape: decodeBodyShape(map['shape']),
            position: Vec3.fromJson(map['position']),
            mass: _optDouble(map, 'mass', 'PhysicsBody') ?? 1.0,
            restitution: _optDouble(map, 'restitution', 'PhysicsBody') ?? 0.3,
            friction: _optDouble(map, 'friction', 'PhysicsBody') ?? 0.5,
            lockRotation: _optBool(map, 'lockRotation', 'PhysicsBody') ?? false,
            control: map['control'] == null
                ? const BodyControl.none()
                : BodyControl.fromJson(map['control']),
            maxSpeed: _optDouble(map, 'maxSpeed', 'PhysicsBody'),
            maxForce: _optDouble(map, 'maxForce', 'PhysicsBody'),
            maxImpulse: _optDouble(map, 'maxImpulse', 'PhysicsBody'),
            velocity: map['velocity'] == null
                ? null
                : Vec3.fromJson(map['velocity']),
            impulse: map['impulse'] == null
                ? null
                : Vec3.fromJson(map['impulse']),
            despawnOnLeave:
                _optBool(map, 'despawnOnLeave', 'PhysicsBody') ?? false,
          ),
        );
      }
    }

    final scene = PhysicsScene(
      gravity: gravity,
      customBodies: customBodies,
      prefabs: Map.unmodifiable(prefabs),
      colliders: List.unmodifiable(colliders),
      kinematics: List.unmodifiable(kinematics),
      heightfield: heightfield,
      bodies: List.unmodifiable(bodies),
    );
    scene.validate();
    return scene;
  }
}

final class _BinWriter {
  final BytesBuilder _bytes = BytesBuilder(copy: false);

  Map<String, int> writeFloat32(Float32List data) {
    final offset = _bytes.length;
    _bytes.add(_encodeFloat32(data));
    return {'offset': offset, 'count': data.length};
  }

  Map<String, int> writeUint32(Uint32List data) {
    final offset = _bytes.length;
    _bytes.add(_encodeUint32(data));
    return {'offset': offset, 'count': data.length};
  }

  Uint8List takeBytes() => _bytes.takeBytes();
}

final class _BinReader {
  _BinReader(this._bin);
  final Uint8List _bin;

  (int offset, int count) _view(Object? raw, String context) {
    if (raw is! Map) {
      throw FormatException('$context binary view must be an object');
    }
    final offset = raw['offset'];
    final count = raw['count'];
    if (offset is! int ||
        count is! int ||
        offset < 0 ||
        (offset & 3) != 0 ||
        count < 0 ||
        count > PhysicsScene.maxSceneBytes ~/ 4 ||
        offset + count * 4 > _bin.length) {
      throw FormatException('Invalid binary view in $context');
    }
    return (offset, count);
  }

  Float32List readFloat32(Object? raw, String context) {
    final (offset, count) = _view(raw, context);
    return decodeLittleEndianFloat32(_bin, offset: offset, count: count);
  }

  Uint32List readUint32(Object? raw, String context) {
    final (offset, count) = _view(raw, context);
    return decodeLittleEndianUint32(_bin, offset: offset, count: count);
  }
}

Uint8List _encodeFloat32(Float32List values) {
  final out = Uint8List(values.length * 4);
  final view = ByteData.sublistView(out);
  for (var i = 0; i < values.length; i++) {
    view.setFloat32(i * 4, values[i], Endian.little);
  }
  return out;
}

Uint8List _encodeUint32(Uint32List values) {
  final out = Uint8List(values.length * 4);
  final view = ByteData.sublistView(out);
  for (var i = 0; i < values.length; i++) {
    view.setUint32(i * 4, values[i], Endian.little);
  }
  return out;
}

/// Decodes [count] little-endian IEEE-754 float32 scalars from [bytes].
Float32List decodeLittleEndianFloat32(
  Uint8List bytes, {
  int offset = 0,
  int? count,
}) {
  final length = count ?? (bytes.length - offset) ~/ 4;
  final view = ByteData.sublistView(bytes, offset, offset + length * 4);
  final out = Float32List(length);
  for (var i = 0; i < length; i++) {
    out[i] = view.getFloat32(i * 4, Endian.little);
  }
  return out;
}

/// Decodes [count] little-endian uint32 scalars from [bytes].
Uint32List decodeLittleEndianUint32(
  Uint8List bytes, {
  int offset = 0,
  int? count,
}) {
  final length = count ?? (bytes.length - offset) ~/ 4;
  final view = ByteData.sublistView(bytes, offset, offset + length * 4);
  final out = Uint32List(length);
  for (var i = 0; i < length; i++) {
    out[i] = view.getUint32(i * 4, Endian.little);
  }
  return out;
}

Float32List _readWireFloat32(
  Map<String, Object?> wire, {
  required String b64Key,
  required String listKey,
  required String context,
}) {
  final rawB64 = wire[b64Key];
  if (rawB64 is String) {
    final bytes = base64Decode(rawB64);
    if ((bytes.length & 3) != 0) {
      throw FormatException('$context base64 length must be a multiple of 4');
    }
    return decodeLittleEndianFloat32(bytes);
  }
  final rawList = wire[listKey];
  if (rawList is List) {
    final out = Float32List(rawList.length);
    for (var i = 0; i < rawList.length; i++) {
      final v = rawList[i];
      if (v is! num || !v.isFinite) {
        throw FormatException('$context must contain finite numbers');
      }
      out[i] = v.toDouble();
    }
    return out;
  }
  throw FormatException('$context requires float array data');
}

Uint32List? _readOptionalWireUint32(
  Map<String, Object?> wire, {
  required String b64Key,
  required String listKey,
  required String context,
}) {
  if (wire[b64Key] == null && wire[listKey] == null) return null;
  final rawB64 = wire[b64Key];
  if (rawB64 is String) {
    final bytes = base64Decode(rawB64);
    if ((bytes.length & 3) != 0) {
      throw FormatException('$context base64 length must be a multiple of 4');
    }
    return decodeLittleEndianUint32(bytes);
  }
  final rawList = wire[listKey];
  if (rawList is List) {
    final out = Uint32List(rawList.length);
    for (var i = 0; i < rawList.length; i++) {
      final v = rawList[i];
      if (v is! int || v < 0) {
        throw FormatException('$context must contain non-negative ints');
      }
      out[i] = v;
    }
    return out;
  }
  throw FormatException('$context must be an index array');
}

void _requireValidId(String id, String context) {
  if (!_idPattern.hasMatch(id)) {
    throw FormatException('$context must match 1..64 [A-Za-z0-9._:-]');
  }
}

void _checkSurfaceMaterial({
  required double restitution,
  required double friction,
}) {
  if (!restitution.isFinite || restitution < 0.0 || restitution > 1.0) {
    throw const FormatException('Surface restitution must be 0.0..1.0');
  }
  if (!friction.isFinite || friction < 0.0 || friction > 2.0) {
    throw const FormatException('Surface friction must be 0.0..2.0');
  }
}

void _checkMotionTiming({
  required double period,
  required double phase,
  required String context,
}) {
  if (!period.isFinite || period < 0.2 || period > 300.0) {
    throw FormatException('$context.period must be 0.2..300.0');
  }
  if (!phase.isFinite || phase < 0.0 || phase > 1.0) {
    throw FormatException('$context.phase must be 0.0..1.0');
  }
}

double _unitCycle(double seconds, double period, double phase) {
  final raw = (seconds / period + phase) % 1.0;
  return raw < 0 ? raw + 1.0 : raw;
}

void _checkBodyMaterial({
  required double mass,
  required double restitution,
  required double friction,
}) {
  if (!mass.isFinite || mass < 0.01 || mass > 10000.0) {
    throw const FormatException('Body mass must be 0.01..10000.0');
  }
  _checkSurfaceMaterial(restitution: restitution, friction: friction);
}

void _validateVertices(
  Float32List vertices, {
  required int minFloats,
  required String context,
}) {
  if (vertices.length < minFloats ||
      vertices.length % 3 != 0 ||
      vertices.any((v) => !v.isFinite)) {
    throw FormatException('$context must be finite XYZ triples (>= $minFloats floats)');
  }
}

void _validateIndices(
  Uint32List indices, {
  required int vertexCount,
  required String context,
}) {
  if (indices.isEmpty ||
      indices.length % 3 != 0 ||
      indices.any((i) => i >= vertexCount)) {
    throw FormatException('$context must be valid triangle vertex index triples');
  }
}

String _reqString(Object? raw, String context) {
  if (raw is! String || raw.isEmpty) {
    throw FormatException('$context must be a non-empty string');
  }
  return raw;
}

double _reqDouble(Map<String, Object?> json, String key, String context) {
  final value = json[key];
  if (value is! num || !value.isFinite) {
    throw FormatException('$context requires finite numeric "$key"');
  }
  return value.toDouble();
}

double? _optDouble(Map<String, Object?> json, String key, String context) {
  final value = json[key];
  if (value == null) return null;
  if (value is! num || !value.isFinite) {
    throw FormatException('$context.$key must be finite numeric');
  }
  return value.toDouble();
}

bool? _optBool(Map<String, Object?> json, String key, String context) {
  final value = json[key];
  if (value == null) return null;
  if (value is! bool) {
    throw FormatException('$context.$key must be bool');
  }
  return value;
}
