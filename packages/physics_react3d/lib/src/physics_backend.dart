import 'dart:typed_data';

/// Shape kind for a dynamic rigid body.
enum DynamicShapeKind { sphere, box, capsule, convex }

/// Validated specification for spawning a kinematic Baked Object.
final class KinematicBodySpec {
  const KinematicBodySpec({
    required this.kind,
    required this.x,
    required this.y,
    required this.z,
    this.qx = 0,
    this.qy = 0,
    this.qz = 0,
    this.qw = 1,
    this.radius = 0.5,
    this.halfX = 0.5,
    this.halfY = 0.5,
    this.halfZ = 0.5,
    this.height = 1.0,
    this.convexVertices,
    this.convexIndices,
    this.restitution = 0.3,
    this.friction = 0.5,
    this.isTrigger = false,
  });

  final DynamicShapeKind kind;
  final double x, y, z;
  final double qx, qy, qz, qw;
  final double radius;
  final double halfX, halfY, halfZ;
  final double height;
  final Float32List? convexVertices;
  final Uint32List? convexIndices;
  final double restitution;
  final double friction;
  final bool isTrigger;
}

/// Validated specification for spawning a managed runtime or pre-placed body.
final class DynamicBodySpec {
  const DynamicBodySpec({
    required this.kind,
    required this.x,
    required this.y,
    required this.z,
    this.qx = 0,
    this.qy = 0,
    this.qz = 0,
    this.qw = 1,
    this.radius = 0.5,
    this.halfX = 0.5,
    this.halfY = 0.5,
    this.halfZ = 0.5,
    this.height = 1.0,
    this.convexVertices,
    this.convexIndices,
    this.mass = 1.0,
    this.restitution = 0.3,
    this.friction = 0.5,
    this.lockRotation = false,
    this.fixed = false,
  });

  final DynamicShapeKind kind;
  final double x, y, z;
  final double qx, qy, qz, qw;
  final double radius;
  final double halfX, halfY, halfZ;
  final double height;
  final Float32List? convexVertices;
  final Uint32List? convexIndices;
  final double mass;
  final double restitution;
  final double friction;
  final bool lockRotation;
  final bool fixed;
}

/// Pose of a dynamic rigid body (world-space position + quaternion orientation).
final class DynamicBodyPose {
  const DynamicBodyPose({
    required this.x,
    required this.y,
    required this.z,
    this.qx = 0,
    this.qy = 0,
    this.qz = 0,
    this.qw = 1,
  });

  final double x, y, z;
  final double qx, qy, qz, qw;
}

/// A newly started contact or trigger overlap between two labeled bodies.
final class BackendCollision {
  const BackendCollision({
    required this.bodyA,
    required this.bodyB,
    required this.isTrigger,
  });

  final String bodyA;
  final String bodyB;
  final bool isTrigger;
}

/// Engine-agnostic 3D rigid-body physics backend driven by [PhysicsWorldModule].
abstract interface class PhysicsBackend {
  void createWorld({
    double gravityX = 0,
    double gravityY = -9.81,
    double gravityZ = 0,
  });

  void setGravity(double gx, double gy, double gz);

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
  });

  void addStaticSphere(
    String id, {
    required double centerX,
    required double centerY,
    required double centerZ,
    required double radius,
    double friction = 0.5,
    double restitution = 0.3,
    bool isTrigger = false,
  });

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
  });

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
  });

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
  });

  void setHeightfield({
    required int cellsX,
    required int cellsZ,
    required double cellSize,
    required Float32List heights,
    double friction = 0.5,
    double restitution = 0.3,
  });

  void removeStaticCollider(String id);

  void addKinematicBody(String id, KinematicBodySpec spec);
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
  });
  void removeKinematicBody(String id);

  void addDynamicBody(String id, DynamicBodySpec spec);
  void setLinearVelocity(String id, {double? vx, double? vy, double? vz});
  void applyForce(
    String id,
    double fx,
    double fy,
    double fz, {
    double? maxSpeed,
    required double seconds,
  });
  void applyImpulse(String id, double ix, double iy, double iz);
  void removeDynamicBody(String id);
  void clearScene();

  void step(double seconds);
  Map<String, DynamicBodyPose> dynamicBodyPoses();
  List<BackendCollision> drainCollisions();
  void dispose();
}
