/// Server-authoritative 3D physics [WorldModule] backed by native
/// `ReactPhysics3D` (plus a deterministic pure-Dart [KinematicBackend] for
/// headless unit tests).
library;

export 'src/kinematic_backend.dart';
export 'src/physics_backend.dart';
export 'src/physics_world_module.dart';
export 'src/react3d_backend.dart';
