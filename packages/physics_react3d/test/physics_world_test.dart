import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:physics_react3d/physics_react3d.dart';
// ignore: implementation_imports
import 'package:reactphysics3d_dart/src/implementation/ffi_physics_common.dart';
import 'package:test/test.dart';

void main() {
  void sendJson(MemoryTransport t, Map<String, Object?> data) =>
      t.send(Uint8List.fromList(utf8.encode(jsonEncode(data))));

  test('custom bodies are disabled before the first scene loads', () async {
    final module = PhysicsWorldModule(capacity: 2);
    final instance = WorldInstance(module, simulationHz: 20);
    addTearDown(instance.close);
    final pair = MemoryTransportPair();
    await instance.runTransport(pair.b, identity: 'did:plc:alice');
    sendJson(pair.a, {
      'cmd': 'addBody',
      'id': 'body',
      'position': [0, 1, 0],
      'shape': {'kind': 'sphere', 'radius': 0.5},
      'mass': 1,
    });
    await Future<void>.delayed(Duration.zero);
    expect(module.rejectedInputs, 1);
  });

  test('PhysicsWorldModule enforces CustomBodyRules (maxPerPlayer, extent, mass, maxSpeed/maxForce/impulse) and clears force on disconnect', () async {
    final backend = KinematicBackend(groundY: 0);
    final module = PhysicsWorldModule.managed(
      capacity: 4,
      backend: backend,
      initialScene: const PhysicsScene(
        gravity: Vec3(0.0, -9.81, 0.0),
        customBodies: CustomBodyRules(
          maxPerPlayer: 1,
          minExtent: 0.25,
          maxExtent: 1.5,
          minMass: 40.0,
          maxMass: 120.0,
          maxSpeed: 6.0,
          maxForce: 1200.0,
          maxImpulse: 300.0,
        ),
      ),
    );
    final instance = WorldInstance(module, simulationHz: 20);
    addTearDown(instance.close);

    final pair = MemoryTransportPair();
    final snapshots = <Map<String, dynamic>>[];
    pair.a.messages.listen((bytes) {
      snapshots.add(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
    });

    await instance.runTransport(pair.b, identity: 'did:plc:alice');
    await Future<void>.delayed(Duration.zero);
    expect(snapshots.last['p'], ['did:plc:alice']);

    // Out-of-bounds mass and oversized extent are rejected cleanly.
    sendJson(pair.a, {
      'cmd': 'addBody',
      'id': 'cheater_heavy',
      'position': [0, 1.5, 0],
      'shape': {'kind': 'sphere', 'radius': 0.5},
      'mass': 9999.0,
    });
    sendJson(pair.a, {
      'cmd': 'addBody',
      'id': 'cheater_giant',
      'position': [0, 1.5, 0],
      'shape': {'kind': 'box', 'halfExtents': [5.0, 5.0, 5.0]},
      'mass': 60.0,
    });
    await Future<void>.delayed(Duration.zero);
    expect(module.rejectedInputs, 2);
    expect(module.dynamicBodyCount, 0);

    // Valid custom character within CustomBodyRules succeeds.
    sendJson(pair.a, {
      'cmd': 'addBody',
      'id': 'avatar_alice',
      'position': [0, 1.5, 0],
      'shape': {'kind': 'capsule', 'radius': 0.4, 'height': 1.8},
      'mass': 60.0,
      'lockRotation': true,
    });
    // Trying to spawn a SECOND distinct custom character ID violates maxPerPlayer: 1.
    sendJson(pair.a, {
      'cmd': 'addBody',
      'id': 'avatar_alice_second',
      'position': [2, 1.5, 0],
      'shape': {'kind': 'sphere', 'radius': 0.4},
      'mass': 60.0,
    });
    await Future<void>.delayed(Duration.zero);
    expect(module.rejectedInputs, 3);
    expect(module.dynamicBodyCount, 1);

    for (var i = 0; i < 20; i++) {
      instance.advance(1 / 20);
    }
    await Future<void>.delayed(Duration.zero);
    final landed = snapshots.last['b']['avatar_alice'] as List;
    expect((landed[1] as num).toDouble(), closeTo(0.9, 0.05));

    // Attempt force/speed hack (fx: 999999) + jump impulse (y: 99999) -> both clamped to caps.
    sendJson(pair.a, {
      'cmd': 'setForce',
      'id': 'avatar_alice',
      'force': [999999.0, 0.0, 0.0],
    });
    sendJson(pair.a, {
      'cmd': 'applyImpulse',
      'id': 'avatar_alice',
      'impulse': [0, 99999.0, 0],
    });
    await Future<void>.delayed(Duration.zero);

    for (var i = 0; i < 12; i++) {
      instance.advance(1 / 20);
    }
    await Future<void>.delayed(Duration.zero);
    final midAir = snapshots.last['b']['avatar_alice'] as List;
    expect((midAir[0] as num).toDouble(), greaterThan(0.5));
    expect((midAir[0] as num).toDouble(), lessThanOrEqualTo(6.0 * 0.6 + 0.1));
    expect((midAir[1] as num).toDouble(), greaterThan(1.1));

    // Unexpected disconnect (1006) clears held force so friction brings her smoothly to rest.
    await pair.a.close(1006, 'Wi-Fi dropped');
    await Future<void>.delayed(Duration.zero);
    final xAtDrop = (snapshots.last['b']['avatar_alice'] as List)[0] as num;
    for (var i = 0; i < 60; i++) {
      instance.advance(1 / 20);
    }
    await Future<void>.delayed(Duration.zero);
    final xStopped = backend.dynamicBodyPoses()['avatar_alice']!.x;
    expect(xStopped, greaterThan(xAtDrop.toDouble()));
    for (var i = 0; i < 10; i++) {
      instance.advance(1 / 20);
    }
    expect(backend.dynamicBodyPoses()['avatar_alice']!.x, closeTo(xStopped, 0.01));
  });

  test('React3dPhysicsBackend native FFI simulates StaticTrimesh, ConvexShape, and upright locked-rotation capsule', () {
    final backend = React3dPhysicsBackend();
    backend.createWorld(gravityX: 0, gravityY: -9.81, gravityZ: 0);
    addTearDown(backend.dispose);

    // Static triangle-mesh floor at y = 0 (two triangles covering [-50..50]).
    final floorVerts = Float32List.fromList([
      -50, 0, -50,
      -50, 0, 50,
      50, 0, 50,
      50, 0, -50,
    ]);
    final floorIdx = Uint32List.fromList([0, 1, 2, 0, 2, 3]);
    backend.addStaticTrimesh(
      'floor_mesh',
      vertices: floorVerts,
      indices: floorIdx,
    );
    backend.addStaticBox(
      'wall',
      centerX: 3,
      centerY: 2,
      centerZ: 0,
      halfX: 0.5,
      halfY: 2,
      halfZ: 10,
    );
    backend.addDynamicBody(
      'avatar',
      const DynamicBodySpec(
        kind: DynamicShapeKind.capsule,
        x: 0,
        y: 1.9,
        z: 0,
        radius: 0.4,
        height: 1.8,
        mass: 70,
        friction: 0.0,
        restitution: 0.0,
        lockRotation: true,
      ),
    );

    final hullVerts = Float32List.fromList([
      -0.4, -0.4, -0.4,
      0.4, -0.4, -0.4,
      0.4, -0.4, 0.4,
      -0.4, -0.4, 0.4,
      0.0, 0.4, 0.0,
      0.0, -8.0, 0.0, // This vertex is outside the indexed hull.
    ]);
    backend.addDynamicBody(
      'convex_prop',
      DynamicBodySpec(
        kind: DynamicShapeKind.convex,
        x: -3,
        y: 1.5,
        z: 0,
        convexVertices: hullVerts,
        convexIndices: Uint32List.fromList([
          0, 1, 2, 0, 2, 3, 0, 4, 1, 1, 4, 2, 2, 4, 3, 3, 4, 0,
        ]),
        mass: 5,
      ),
    );

    for (var i = 0; i < 30; i++) {
      backend.step(1 / 20);
    }
    final poses = backend.dynamicBodyPoses();
    expect(poses['avatar']!.y, closeTo(0.9, 0.1));
    expect(poses['avatar']!.qw, closeTo(1.0, 1e-4));
    expect(poses['convex_prop']!.y, closeTo(0.4, 0.2));

    backend.applyImpulse('avatar', 0, 350, 0);
    for (var i = 0; i < 40; i++) {
      backend.applyForce('avatar', 1200, 0, 0, maxSpeed: 6.0, seconds: 1 / 20);
      backend.step(1 / 20);
    }
    final blocked = backend.dynamicBodyPoses()['avatar']!;
    expect(blocked.x, greaterThan(1.5));
    expect(blocked.x, lessThan(2.35));
    expect(blocked.qw, closeTo(1.0, 1e-4));
  });

  test('native terrains use cell size and static convex indices', () {
    final backend = React3dPhysicsBackend()
      ..createWorld(gravityX: 0, gravityY: -9.81, gravityZ: 0)
      ..setHeightfield(
        cellsX: 2,
        cellsZ: 2,
        cellSize: 4,
        heights: Float32List(9),
        restitution: 0,
      );
    addTearDown(backend.dispose);
    backend.addStaticConvex(
      'platform',
      vertices: Float32List.fromList([
        -1, 0, -1,
        1, 0, -1,
        1, 0, 1,
        -1, 0, 1,
        -1, 1, -1,
        1, 1, -1,
        1, 1, 1,
        -1, 1, 1,
        0, 4, 0, // Outside the indexed platform.
      ]),
      indices: Uint32List.fromList([
        0, 1, 2, 0, 2, 3,
        4, 6, 5, 4, 7, 6,
        0, 4, 5, 0, 5, 1,
        1, 5, 6, 1, 6, 2,
        2, 6, 7, 2, 7, 3,
        3, 7, 4, 3, 4, 0,
      ]),
      restitution: 0,
    );
    for (final (id, coordinate) in [('terrain-ball', 3.0), ('platform-ball', 0.0)]) {
      backend.addDynamicBody(
        id,
        DynamicBodySpec(
          kind: DynamicShapeKind.sphere,
          x: coordinate,
          y: 5,
          z: coordinate,
          radius: 0.25,
          mass: 1,
          restitution: 0,
        ),
      );
    }
    for (var i = 0; i < 240; i++) {
      backend.step(1 / 120);
    }
    final poses = backend.dynamicBodyPoses();
    expect(poses['terrain-ball']!.y, closeTo(0.25, 0.03));
    expect(poses['platform-ball']!.y, closeTo(1.25, 0.03));
  });

  test('PhysicsWorldModule keeps Baked Objects immutable, enforces fixed & dynamic prefabs, BodyControl, idempotent loadScene, and trigger collisions', () async {
    final backend = React3dPhysicsBackend();
    final loadedSources = <PhysicsSceneSource>[];
    final module = PhysicsWorldModule.managed(
      capacity: 4,
      backend: backend,
      initialSceneSource: const PhysicsSceneSource.asset('scenes/zero_g.dphys'),
      onLoadScene: (source) async {
        loadedSources.add(source);
        return const PhysicsScene(
          gravity: Vec3(0.0, -9.81, 0.0),
          customBodies: CustomBodyRules(maxPerPlayer: 2),
        );
      },
      initialScene: const PhysicsScene(
        gravity: Vec3(0.0, 0.0, 0.0),
        customBodies: CustomBodyRules.disabled,
        prefabs: {
          'snowball': PhysicsPrefab(
            shape: SphereShape(radius: 0.15),
            mass: 0.4,
            maxImpulse: 12.0,
            maxPerPlayer: 2,
          ),
          'wood_wall': PhysicsPrefab.fixed(
            shape: BoxShape(halfExtents: Vec3(2.0, 2.0, 0.25)),
            maxPerPlayer: 2,
          ),
        },
        colliders: [
          StaticSphere(
            id: 'pocket_north',
            center: Vec3(0.0, 0.5, 3.0),
            radius: 0.8,
            collision: CollisionKind.trigger,
          ),
        ],
        bodies: [
          PhysicsBody(
            id: 'cue_ball',
            shape: SphereShape(radius: 0.25),
            position: Vec3(0.0, 0.5, 0.0),
            mass: 1.0,
            control: BodyControl.anyone(),
            maxImpulse: 20.0,
          ),
          PhysicsBody(
            id: 'alice_ship',
            shape: BoxShape(halfExtents: Vec3(0.5, 0.5, 0.5)),
            position: Vec3(-2.0, 0.5, 0.0),
            mass: 2.0,
            control: BodyControl.player('did:plc:alice'),
          ),
        ],
      ),
    );
    final instance = WorldInstance(module, simulationHz: 20);
    addTearDown(instance.close);

    final alicePair = MemoryTransportPair();
    final bobPair = MemoryTransportPair();
    final aliceSnapshots = <Map<String, dynamic>>[];
    final aliceAcks = <Map<String, dynamic>>[];
    final bobSnapshots = <Map<String, dynamic>>[];
    final bobAcks = <Map<String, dynamic>>[];
    alicePair.a.messages.listen((bytes) {
      final msg = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      if (msg.containsKey('ack')) {
        aliceAcks.add(msg);
      } else {
        aliceSnapshots.add(msg);
      }
    });
    bobPair.a.messages.listen((bytes) {
      final msg = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      if (msg.containsKey('ack')) {
        bobAcks.add(msg);
      } else {
        bobSnapshots.add(msg);
      }
    });
    final snapshots = aliceSnapshots;

    await instance.runTransport(alicePair.b, identity: 'did:plc:alice');
    await instance.runTransport(bobPair.b, identity: 'did:plc:bob');
    await Future<void>.delayed(Duration.zero);

    // Runtime static-collider mutations and removing baked bodies are rejected,
    // and Bob cannot spawn custom addBody or steer alice_ship.
    sendJson(alicePair.a, {
      'cmd': 'addBox',
      'id': 'hack_wall',
      'center': [0, 0, 0],
      'halfExtents': [1, 1, 1],
    });
    sendJson(alicePair.a, {'cmd': 'removeCollider', 'id': 'pocket_north'});
    sendJson(alicePair.a, {'cmd': 'clearScene'});
    sendJson(alicePair.a, {'cmd': 'removeBody', 'id': 'cue_ball'});
    sendJson(bobPair.a, {
      'cmd': 'addBody',
      'id': 'cheat',
      'position': [0, 1, 0],
      'shape': {'kind': 'sphere', 'radius': 0.5},
      'mass': 50.0,
    });
    sendJson(bobPair.a, {'cmd': 'setForce', 'id': 'alice_ship', 'force': [100.0, 0.0, 0.0]});
    await Future<void>.delayed(Duration.zero);
    expect(module.rejectedInputs, 6);

    // Alice places a fixed rotated wall prefab at x=2 (2x2x0.25 rotated 90 deg around Y -> thin wall at x=2).
    sendJson(alicePair.a, {
      'cmd': 'spawnPrefab',
      'prefab': 'wood_wall',
      'id': 'wall_1',
      'position': [2.0, 0.5, 0.0],
      'rotation': [0.0, 0.70710678, 0.0, 0.70710678],
    });
    // Players cannot drive or remove another player's fixed prefab, nor collide with static collider IDs.
    sendJson(alicePair.a, {'cmd': 'setForce', 'id': 'wall_1', 'force': [100.0, 0.0, 0.0]});
    sendJson(alicePair.a, {'cmd': 'applyImpulse', 'id': 'wall_1', 'impulse': [5.0, 0.0, 0.0]});
    sendJson(bobPair.a, {'cmd': 'removeBody', 'id': 'wall_1'});
    sendJson(bobPair.a, {
      'cmd': 'spawnPrefab',
      'prefab': 'wood_wall',
      'id': 'pocket_north',
      'position': [5.0, 0.5, 0.0],
    });
    await Future<void>.delayed(Duration.zero);
    expect(module.rejectedInputs, 10);

    // Bob CAN spawn up to maxPerPlayer=2 'snowball' prefabs; 3rd is rejected.
    sendJson(bobPair.a, {
      'cmd': 'spawnPrefab',
      'prefab': 'snowball',
      'id': 's1',
      'position': [0.0, 0.5, 0.0],
    });
    sendJson(bobPair.a, {
      'cmd': 'spawnPrefab',
      'prefab': 'snowball',
      'id': 's2',
      'position': [2.8, 0.5, 0.0],
    });
    sendJson(bobPair.a, {
      'cmd': 'spawnPrefab',
      'prefab': 'snowball',
      'id': 's3',
      'position': [3.0, 0.5, 0.0],
    });
    await Future<void>.delayed(Duration.zero);
    expect(module.rejectedInputs, 11);

    // Fire s1 east toward wall_1 at x=2 (v = 4 m/s -> 0.2 m/step, so no tunneling);
    // the fixed wall blocks s1 before x=2 while staying stationary at x=2.
    sendJson(bobPair.a, {
      'cmd': 'applyImpulse',
      'id': 's1',
      'impulse': [1.6, 0.0, 0.0],
    });
    // Bob CAN strike cue_ball because control == BodyControl.anyone().
    sendJson(bobPair.a, {
      'cmd': 'applyImpulse',
      'id': 'cue_ball',
      'impulse': [0, 0, 8.0],
    });
    await Future<void>.delayed(Duration.zero);

    for (var i = 0; i < 12; i++) {
      instance.advance(1 / 20);
    }
    await Future<void>.delayed(Duration.zero);

    final wallPose = snapshots.last['b']['wall_1'] as List;
    expect((wallPose[0] as num).toDouble(), closeTo(2.0, 1e-4));
    expect((wallPose[4] as num).toDouble(), closeTo(0.7071, 1e-3));
    expect((wallPose[6] as num).toDouble(), closeTo(0.7071, 1e-3));
    final s1Pose = snapshots.last['b']['s1'] as List;
    expect((s1Pose[0] as num).toDouble(), lessThan(2.0));

    final cueMoved = snapshots.last['b']['cue_ball'] as List;
    expect((cueMoved[2] as num).toDouble(), greaterThan(2.2));
    expect(
      snapshots.any((s) {
        final c = s['c'] as List?;
        return c != null &&
            c.any(
              (e) =>
                  e is List &&
                  ((e[0] == 'cue_ball' && e[1] == 'pocket_north') ||
                      (e[0] == 'pocket_north' && e[1] == 'cue_ball')) &&
                  e[2] == 1,
            );
      }),
      isTrue,
    );

    // Alice can remove her placed wall_1; it disappears from subsequent snapshots.
    sendJson(alicePair.a, {'cmd': 'removeBody', 'id': 'wall_1'});
    await Future<void>.delayed(Duration.zero);
    instance.advance(1 / 20);
    await Future<void>.delayed(Duration.zero);
    expect((snapshots.last['b'] as Map).containsKey('wall_1'), isFalse);

    // Calling loadScene with the already-active scene is an idempotent no-op:
    // onLoadScene is not called, existing dynamic bodies (s1) stay intact, and rejectedInputs is unchanged.
    sendJson(bobPair.a, {
      'cmd': 'loadScene',
      'req': 2,
      'scene': const PhysicsSceneSource.asset('scenes/zero_g.dphys').toJson(),
    });
    await Future<void>.delayed(Duration.zero);
    expect(loadedSources, isEmpty);
    expect(module.rejectedInputs, 11);
    expect(module.sceneRevision, 1);
    expect(module.dynamicBodyCount, greaterThan(0));
    expect((snapshots.last['b'] as Map).containsKey('s1'), isTrue);
    expect(bobAcks.last, {'ack': 2});

    // Any connected client (Bob or Alice) can load a new scene immediately.
    sendJson(bobPair.a, {
      'cmd': 'loadScene',
      'req': 3,
      'scene': const PhysicsSceneSource.asset('scenes/station.dphys').toJson(),
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(loadedSources, [
      const PhysicsSceneSource.asset('scenes/station.dphys'),
    ]);
    expect(module.gravity, const Vec3(0.0, -9.81, 0.0));
    expect(module.sceneRevision, 2);
    expect(bobAcks.last['ack'], 3);
    expect(bobAcks.last['err'], isNull);
    expect(aliceSnapshots.last.containsKey('l'), isFalse);
    expect(aliceSnapshots.last['sr'], 2);
    expect(aliceSnapshots.last['s'], {
      'kind': 'asset',
      'path': 'scenes/station.dphys',
    });

    // Explicit reload: true forces reloading the already-active scene.
    sendJson(alicePair.a, {
      'cmd': 'loadScene',
      'req': 4,
      'reload': true,
      'scene': const PhysicsSceneSource.asset('scenes/station.dphys').toJson(),
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(loadedSources.length, 2);
    expect(module.sceneRevision, 3);
    expect(aliceAcks.last, {'ack': 4});

    // Alice switches to another scene cleanly.
    sendJson(alicePair.a, {
      'cmd': 'loadScene',
      'req': 5,
      'scene': const PhysicsSceneSource.asset('scenes/courtyard.dphys').toJson(),
    });
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(loadedSources.length, 3);
    expect(aliceAcks.last['ack'], 5);
    expect(aliceAcks.last['err'], isNull);
    expect(module.sceneRevision, 4);
    expect(
      module.sceneSource,
      const PhysicsSceneSource.asset('scenes/courtyard.dphys'),
    );
  });

  test('PhysicsWorldModule coalesces concurrent loadScene calls for the same target', () async {
    final loaded = <PhysicsSceneSource>[];
    final module = PhysicsWorldModule.managed(
      capacity: 4,
      backend: KinematicBackend(groundY: 0),
      onLoadScene: (source) async {
        loaded.add(source);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return PhysicsScene(
          gravity: source == const PhysicsSceneSource.asset('scenes/moon.dphys')
              ? const Vec3(0.0, -1.62, 0.0)
              : Vec3.earthGravity,
          customBodies: const CustomBodyRules(maxPerPlayer: 1),
        );
      },
    );
    final instance = WorldInstance(module, simulationHz: 20);
    addTearDown(instance.close);

    final alicePair = MemoryTransportPair();
    final bobPair = MemoryTransportPair();
    final aliceAcks = <Map<String, dynamic>>[];
    alicePair.a.messages.listen((bytes) {
      final msg = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      if (msg.containsKey('ack')) aliceAcks.add(msg);
    });
    final bobAcks = <Map<String, dynamic>>[];
    bobPair.a.messages.listen((bytes) {
      final msg = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      if (msg.containsKey('ack')) bobAcks.add(msg);
    });

    await instance.runTransport(alicePair.b, identity: 'did:plc:alice');
    await instance.runTransport(bobPair.b, identity: 'did:plc:bob');
    await Future<void>.delayed(Duration.zero);

    sendJson(alicePair.a, {
      'cmd': 'loadScene',
      'req': 10,
      'scene': const PhysicsSceneSource.asset('scenes/moon.dphys').toJson(),
    });
    sendJson(bobPair.a, {
      'cmd': 'loadScene',
      'req': 11,
      'scene': const PhysicsSceneSource.asset('scenes/moon.dphys').toJson(),
    });
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(loaded, [const PhysicsSceneSource.asset('scenes/moon.dphys')]);
    expect(module.rejectedInputs, 0);
    expect(aliceAcks.last, {'ack': 10});
    expect(bobAcks.last, {'ack': 11});
    expect(module.gravity, const Vec3(0.0, -1.62, 0.0));
    expect(module.sceneSource, const PhysicsSceneSource.asset('scenes/moon.dphys'));
  });

  test('React3dPhysicsBackend isolates concurrent worlds and frees all native shapes/meshes on removal and clearScene', () {
    final worldA = React3dPhysicsBackend()
      ..createWorld(gravityX: 0, gravityY: -9.81, gravityZ: 0);
    final worldB = React3dPhysicsBackend()
      ..createWorld(gravityX: 0, gravityY: 4.0, gravityZ: 0);
    addTearDown(worldA.dispose);
    addTearDown(worldB.dispose);

    worldA.addStaticBox(
      'floor',
      centerX: 0,
      centerY: -0.5,
      centerZ: 0,
      halfX: 10,
      halfY: 0.5,
      halfZ: 10,
    );
    worldA.addStaticSphere(
      'zone',
      centerX: 0,
      centerY: 0.5,
      centerZ: 0,
      radius: 1.5,
      isTrigger: true,
    );
    worldA.addDynamicBody(
      'ball',
      const DynamicBodySpec(kind: DynamicShapeKind.sphere, x: 0, y: 0.6, z: 0, radius: 0.3),
    );

    // Same coordinates in worldB must never see worldA's floor or trigger.
    worldB.addDynamicBody(
      'ball',
      const DynamicBodySpec(kind: DynamicShapeKind.sphere, x: 0, y: 0.6, z: 0, radius: 0.3),
    );

    final worldACollisions = <BackendCollision>[];
    final worldBCollisions = <BackendCollision>[];
    for (var i = 0; i < 20; i++) {
      worldA.step(1 / 20);
      worldB.step(1 / 20);
      worldACollisions.addAll(worldA.drainCollisions());
      worldBCollisions.addAll(worldB.drainCollisions());
    }

    expect(worldA.dynamicBodyPoses()['ball']!.y, closeTo(0.3, 0.15));
    expect(worldACollisions.any((c) => c.isTrigger), isTrue);
    expect(worldB.dynamicBodyPoses()['ball']!.y, greaterThan(2.0));
    expect(worldBCollisions, isEmpty);

    // Spawn and remove static meshes, heightfield, and 200 dynamic bodies in worldA;
    // verify zero leaked native resources remain after removal/clearScene.
    final commonA = worldA.debugEngine!.physicsCommon as FFIPhysicsCommon;
    final hullVerts = Float32List.fromList([
      -0.4, -0.4, -0.4,
      0.4, -0.4, -0.4,
      0.4, -0.4, 0.4,
      -0.4, -0.4, 0.4,
      0.0, 0.4, 0.0,
    ]);
    final meshVerts = Float32List.fromList([
      -2, 0, -2,
      -2, 0, 2,
      2, 0, 2,
      2, 0, -2,
    ]);
    final meshIdx = Uint32List.fromList([0, 1, 2, 0, 2, 3]);

    worldA.addStaticTrimesh('mesh', vertices: meshVerts, indices: meshIdx);
    worldA.addStaticConvex('hull_wall', vertices: hullVerts, posX: 4);
    worldA.addStaticCapsule(
      'cap_post',
      baseX: -3,
      baseY: 0,
      baseZ: 0,
      topX: -3,
      topY: 2,
      topZ: 0,
      radius: 0.3,
    );
    worldA.setHeightfield(
      cellsX: 2,
      cellsZ: 2,
      cellSize: 1.0,
      heights: Float32List.fromList([0, 0.1, 0, 0.1, 0.2, 0.1, 0, 0.1, 0]),
    );
    for (var i = 0; i < 200; i++) {
      final kind = DynamicShapeKind.values[i % DynamicShapeKind.values.length];
      worldA.addDynamicBody(
        'temp_${i % 4}',
        DynamicBodySpec(
          kind: kind,
          x: (i % 4).toDouble(),
          y: 2.0,
          z: 0,
          convexVertices: kind == DynamicShapeKind.convex ? hullVerts : null,
        ),
      );
      if (i % 5 == 0) {
        worldA.removeDynamicBody('temp_${i % 4}');
      }
    }
    worldA.removeStaticCollider('mesh');
    worldA.removeStaticCollider('hull_wall');
    worldA.removeStaticCollider('cap_post');

    worldA.clearScene();
    expect(commonA.resources, isEmpty);
    expect(commonA.worlds.single.getNbRigidBodies(), 0);
  });

  test('Native React3dPhysicsBackend: swinging kinematic pendulum knocks dynamic player back even with active force, and ice vs grippy friction works', () async {
    final backend = React3dPhysicsBackend();
    final module = PhysicsWorldModule.managed(
      capacity: 4,
      backend: backend,
      initialScene: const PhysicsScene(
        gravity: Vec3(0.0, -9.81, 0.0),
        prefabs: {
          'soldier': PhysicsPrefab(
            shape: CapsuleShape(radius: 0.35, height: 1.8),
            mass: 70.0,
            friction: 0.5,
            restitution: 0.4,
            lockRotation: true,
            maxSpeed: 6.0,
            maxForce: 1500.0,
            maxPerPlayer: 2,
          ),
        },
        colliders: [
          StaticBox(
            id: 'ice_floor',
            center: Vec3(0.0, -0.5, 0.0),
            halfExtents: Vec3(20.0, 0.5, 10.0),
            friction: 0.0,
            restitution: 0.1,
          ),
          StaticBox(
            id: 'grip_floor',
            center: Vec3(0.0, -0.5, 25.0),
            halfExtents: Vec3(20.0, 0.5, 10.0),
            friction: 1.2,
            restitution: 0.1,
          ),
        ],
        kinematics: [
          PhysicsKinematic(
            id: 'pendulum',
            shape: BoxShape(halfExtents: Vec3(0.8, 0.8, 0.8)),
            position: Vec3(0.0, 1.0, 0.0),
            motion: KinematicMotion.pendulum(
              pivot: Vec3(0.0, 5.0, 0.0),
              axis: Vec3(0.0, 0.0, 1.0),
              maxAngle: 1.0,
              period: 1.6,
              phase: 0.25,
            ),
            restitution: 0.9,
          ),
          PhysicsKinematic(
            id: 'elevator',
            shape: BoxShape(halfExtents: Vec3(1.5, 0.25, 1.5)),
            position: Vec3(0.0, 0.25, -8.0),
            motion: KinematicMotion.linear(
              offset: Vec3(0.0, 3.0, 0.0),
              period: 2.0,
            ),
            friction: 0.9,
          ),
        ],
        bodies: [
          PhysicsBody(
            id: 'ice_box',
            shape: BoxShape(halfExtents: Vec3(0.4, 0.4, 0.4)),
            position: Vec3(-5.0, 0.45, 5.0),
            mass: 10.0,
            friction: 0.8,
            velocity: Vec3(4.0, 0.0, 0.0),
          ),
          PhysicsBody(
            id: 'grip_box',
            shape: BoxShape(halfExtents: Vec3(0.4, 0.4, 0.4)),
            position: Vec3(-5.0, 0.45, 25.0),
            mass: 10.0,
            friction: 0.8,
            velocity: Vec3(4.0, 0.0, 0.0),
          ),
        ],
      ),
    );
    final instance = WorldInstance(module, simulationHz: 20);
    addTearDown(instance.close);

    final alicePair = MemoryTransportPair();
    final snapshots = <Map<String, dynamic>>[];
    alicePair.a.messages.listen((bytes) {
      snapshots.add(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
    });
    await instance.runTransport(alicePair.b, identity: 'did:plc:alice');
    await Future<void>.delayed(Duration.zero);

    // Spawn Alice slightly to the left of the pendulum swing center and push +X into it!
    sendJson(alicePair.a, {
      'cmd': 'spawnPrefab',
      'prefab': 'soldier',
      'id': 'alice',
      'position': [-1.2, 1.0, 0.0],
    });
    // Also spawn a rider standing on the elevator at z = -8.
    sendJson(alicePair.a, {
      'cmd': 'spawnPrefab',
      'prefab': 'soldier',
      'id': 'rider',
      'position': [0.0, 1.45, -8.0],
    });
    await Future<void>.delayed(Duration.zero);

    sendJson(alicePair.a, {
      'cmd': 'setForce',
      'id': 'alice',
      'force': [300.0, 0.0, 0.0],
    });
    await Future<void>.delayed(Duration.zero);

    var minAliceX = 0.0;
    var sawPendulumCollision = false;
    var maxRiderY = 0.0;
    for (var i = 0; i < 24; i++) {
      instance.advance(1 / 20);
      await Future<void>.delayed(Duration.zero);
      final snap = snapshots.last;
      final bodies = snap['b'] as Map<String, dynamic>;
      final ax = ((bodies['alice'] as List)[0] as num).toDouble();
      final ry = ((bodies['rider'] as List)[1] as num).toDouble();
      if (ax < minAliceX) minAliceX = ax;
      if (ry > maxRiderY) maxRiderY = ry;
      final colls = snap['c'] as List?;
      if (colls != null &&
          colls.any((c) => (c as List).contains('pendulum') && c.contains('alice'))) {
        sawPendulumCollision = true;
      }
    }

    // Pendulum streamed in snapshots, collided with Alice, and knocked her well left (past -1.2).
    final lastBodies = snapshots.last['b'] as Map<String, dynamic>;
    expect(lastBodies.containsKey('pendulum'), isTrue);
    expect(sawPendulumCollision, isTrue);
    expect(minAliceX, lessThan(-1.5));

    // Elevator lifted rider upward from ~1.4m.
    expect(maxRiderY, greaterThan(3.0));

    // Ice box kept sliding much further than the box on the grippy floor.
    final iceX = ((lastBodies['ice_box'] as List)[0] as num).toDouble();
    final gripX = ((lastBodies['grip_box'] as List)[0] as num).toDouble();
    expect(iceX - gripX, greaterThan(1.5));
  });
}
