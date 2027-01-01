import 'dart:typed_data';

import 'package:devolve_worlds/devolve_worlds.dart';
import 'package:test/test.dart';

void main() {
  test('.dphys binary codec round-trips all primitives, meshes, heightfield, prefabs, and bodies', () {
    final trimeshVerts = Float32List.fromList([
      -10, 0, -10,
      10, 0, -10,
      10, 0, 10,
      -10, 0, 10,
    ]);
    final trimeshIdx = Uint32List.fromList([0, 1, 2, 0, 2, 3]);
    final convexVerts = Float32List.fromList([
      -0.5, -0.5, -0.5,
      0.5, -0.5, -0.5,
      0.5, -0.5, 0.5,
      -0.5, -0.5, 0.5,
      0.0, 0.8, 0.0,
    ]);
    final hfHeights = Float32List.fromList([0.0, 0.5, 0.5, 1.0]);

    final scene = PhysicsScene(
      gravity: const Vec3(0.0, -9.81, 0.0),
      customBodies: const CustomBodyRules(
        maxPerPlayer: 1,
        minExtent: 0.25,
        maxExtent: 1.5,
        minMass: 35.0,
        maxMass: 220.0,
        maxSpeed: 8.0,
        maxForce: 2400.0,
        maxImpulse: 400.0,
      ),
      prefabs: {
        'snowball': const PhysicsPrefab(
          shape: SphereShape(radius: 0.15),
          mass: 0.4,
          maxForce: 500.0,
          maxImpulse: 12.0,
          maxPerPlayer: 3,
        ),
        'shard': PhysicsPrefab(
          shape: ConvexShape(vertices: convexVerts),
          mass: 1.5,
          maxPerPlayer: 2,
        ),
        'wood_wall': const PhysicsPrefab.fixed(
          shape: BoxShape(halfExtents: Vec3(1.5, 1.5, 0.15)),
          maxPerPlayer: 6,
        ),
      },
      colliders: [
        const StaticBox(
          id: 'floor',
          center: Vec3(0.0, -0.5, 0.0),
          halfExtents: Vec3(30.0, 0.5, 30.0),
          friction: 0.0,
          restitution: 0.1,
        ),
        const StaticSphere(
          id: 'goal',
          center: Vec3(0.0, 1.0, -28.0),
          radius: 2.5,
          collision: CollisionKind.trigger,
        ),
        const StaticCapsule(
          id: 'pillar',
          base: Vec3(4.0, 0.0, -4.0),
          top: Vec3(4.0, 3.0, -4.0),
          radius: 0.4,
        ),
        StaticTrimesh(
          id: 'ramp_mesh',
          vertices: trimeshVerts,
          indices: trimeshIdx,
          position: const Vec3(1.0, 0.0, 2.0),
        ),
        StaticConvex(
          id: 'rock_hull',
          vertices: convexVerts,
          position: const Vec3(-3.0, 0.5, 0.0),
        ),
      ],
      heightfield: PhysicsHeightfield(
        cellsX: 1,
        cellsZ: 1,
        cellSize: 4.0,
        heights: hfHeights,
        friction: 0.9,
        restitution: 0.2,
      ),
      kinematics: const [
        PhysicsKinematic(
          id: 'elevator',
          shape: BoxShape(halfExtents: Vec3(2.0, 0.25, 2.0)),
          position: Vec3(0.0, 1.0, -10.0),
          motion: KinematicMotion.linear(
            offset: Vec3(0.0, 5.0, 0.0),
            period: 4.0,
            curve: KinematicCurve.triangle,
          ),
          friction: 0.8,
        ),
        PhysicsKinematic(
          id: 'pendulum_1',
          shape: BoxShape(halfExtents: Vec3(1.0, 0.4, 0.2)),
          position: Vec3(0.0, 1.5, 0.0),
          motion: KinematicMotion.pendulum(
            pivot: Vec3(0.0, 5.5, 0.0),
            axis: Vec3(0.0, 0.0, 1.0),
            maxAngle: 1.05,
            period: 3.0,
          ),
          restitution: 0.9,
        ),
      ],
      bodies: [
        const PhysicsBody(
          id: 'barrel_1',
          shape: CapsuleShape(radius: 0.35, height: 1.0),
          position: Vec3(2.0, 1.0, -3.0),
          mass: 12.0,
          restitution: 0.2,
          friction: 0.6,
          lockRotation: true,
          control: BodyControl.anyone(),
          maxSpeed: 6.0,
          maxImpulse: 250.0,
          velocity: Vec3(0.0, 0.0, 1.0),
          impulse: Vec3(0.0, 10.0, 0.0),
          despawnOnLeave: false,
        ),
        const PhysicsBody(
          id: 'crate_1',
          shape: BoxShape(halfExtents: Vec3(0.5, 0.5, 0.5)),
          position: Vec3(-2.0, 0.5, 0.0),
          control: BodyControl.player('did:plc:alice1234567890'),
        ),
        PhysicsBody(
          id: 'crystal_1',
          shape: ConvexShape(vertices: convexVerts),
          position: const Vec3(0.0, 2.0, 0.0),
        ),
      ],
    );

    final bytes = scene.toBytes();
    expect(String.fromCharCodes(bytes.sublist(0, 4)), 'DPHY');
    final decoded = PhysicsScene.fromBytes(bytes);

    expect(decoded.gravity, const Vec3(0.0, -9.81, 0.0));
    expect(decoded.customBodies.maxPerPlayer, 1);
    expect(decoded.customBodies.minExtent, 0.25);
    expect(decoded.customBodies.maxMass, 220.0);
    expect(decoded.customBodies.maxForce, 2400.0);
    expect(decoded.prefabs.keys, containsAll(['snowball', 'shard', 'wood_wall']));
    expect(decoded.prefabs['snowball']!.motion, BodyMotion.dynamic);
    expect(decoded.prefabs['snowball']!.maxForce, 500.0);
    expect(decoded.prefabs['snowball']!.maxPerPlayer, 3);
    expect(decoded.prefabs['wood_wall']!.motion, BodyMotion.fixed);
    expect(decoded.prefabs['wood_wall']!.isFixed, isTrue);
    expect(decoded.prefabs['wood_wall']!.maxPerPlayer, 6);
    expect((decoded.prefabs['shard']!.shape as ConvexShape).vertices, convexVerts);

    expect(decoded.colliders, hasLength(5));
    expect(decoded.colliders[0], isA<StaticBox>());
    expect(decoded.colliders[0].friction, 0.0);
    expect(decoded.colliders[0].restitution, 0.1);
    expect((decoded.colliders[1] as StaticSphere).collision, CollisionKind.trigger);
    expect((decoded.colliders[2] as StaticCapsule).top, const Vec3(4.0, 3.0, -4.0));
    final mesh = decoded.colliders[3] as StaticTrimesh;
    expect(mesh.vertices, trimeshVerts);
    expect(mesh.indices, trimeshIdx);
    expect(mesh.position, const Vec3(1.0, 0.0, 2.0));
    expect((decoded.colliders[4] as StaticConvex).vertices, convexVerts);

    expect(decoded.heightfield?.cellsX, 1);
    expect(decoded.heightfield?.heights, hfHeights);
    expect(decoded.heightfield?.friction, 0.9);
    expect(decoded.heightfield?.restitution, 0.2);

    expect(decoded.kinematics, hasLength(2));
    expect(decoded.kinematics[0].id, 'elevator');
    expect((decoded.kinematics[0].motion as LinearKinematicMotion).curve, KinematicCurve.triangle);
    expect(decoded.kinematics[1].restitution, 0.9);
    final pendMotion = decoded.kinematics[1].motion as PendulumKinematicMotion;
    final swing = pendMotion.poseAt(pendMotion.period * 0.25, decoded.kinematics[1].position, decoded.kinematics[1].rotation);
    expect(swing.position.x, greaterThan(2.5));
    expect(swing.position.y, greaterThan(1.5));

    expect(decoded.bodies, hasLength(3));
    expect(decoded.bodies[0].lockRotation, isTrue);
    expect(decoded.bodies[0].control, const BodyControl.anyone());
    expect(decoded.bodies[1].control, const BodyControl.player('did:plc:alice1234567890'));
    expect((decoded.bodies[2].shape as ConvexShape).vertices, convexVerts);
  });

  test('rejects invalid .dphys payloads, path traversal, and out-of-bounds shapes', () {
    expect(() => PhysicsScene.fromBytes(Uint8List(8)), throwsFormatException);
    expect(
      () => PhysicsScene.fromBytes(Uint8List.fromList('NOPE012345678901'.codeUnits)),
      throwsFormatException,
    );
    const traversal = PhysicsSceneSource.asset('../secret.dphys');
    expect(traversal.toJson, throwsFormatException);
    const badBlob = PhysicsSceneSource.blob(did: 'not-a-did', cid: 'bafy123456789');
    expect(badBlob.toJson, throwsFormatException);

    // Fits-extent bounds check for Box/Sphere/Capsule/Convex
    const small = SphereShape(radius: 0.25);
    const big = BoxShape(halfExtents: Vec3(2.0, 0.5, 0.5));
    expect(small.fitsExtentBounds(0.25, 1.5), isTrue);
    expect(big.fitsExtentBounds(0.25, 1.5), isFalse);
    final hull = ConvexShape(
      vertices: Float32List.fromList([
        -0.5, -0.5, -0.5,
        0.5, -0.5, -0.5,
        0.0, 0.5, 0.0,
        0.0, -0.5, 0.5,
      ]),
    );
    expect(hull.fitsExtentBounds(0.25, 1.5), isTrue);
    expect(hull.fitsExtentBounds(0.6, 1.5), isFalse);
  });
}
