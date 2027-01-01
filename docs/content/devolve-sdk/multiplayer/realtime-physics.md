---
title: Physics
description: Run 20 Hz server-side 3D rigid-body physics with ReactPhysics3D from signed .dphys scenes and interpolate live bodies on the client.
---

In multiplayer games, a player's client usually shouldn't decide where it's allowed to go. Otherwise, players can hack their client to teleport, walk through walls, or hit objects with infinite force. You usually want some kind of server-side physics to keep the playing field fair.

Devolve gives you two options for handling this. First, you can write your own physics manager, compile to WebAssembly, and bundle the compiled module when you publish your game. When a client connects to a World, the runtime will load your module and start running your custom physics code.

The second is to use the managed Devolve **Realtime Physics** endpoint. You register a set of standard physics primitives (colliders, gravity, etc) and the service does most of the heavy lifting for you; you just need to wire it up to your client renderer. This is the easiest and most cost effective option, for both you and Devolve.

Keep in mind that this only handles *physics*. Higher-level game concepts like damage, death and respawns need to be handled client-side via the [Relay](/docs/relay/), or inside a [Custom WebAssembly](/docs/custom-wasm/) module (or your own server) if you don't want to blindly trust game clients.

## Enabling Realtime Physics

Before your game can use the Devolve physics service, you must enable the Managed Realtime Service for your game in the [portal](https://devolve.gg/publish/) or via the CLI (`devolve realtime enable GAME_ID`).

> To help manage server load, each publisher account can only connect 3 games to the Managed Realtime Service. We may adjust these limits in future.

Next, add a `physics` key to your game's `devolve.json`.

```json
{
  "format": 1,
  "name": "Courtyard Arena",
  "physics": {}
}
```

Later, we'll explain how to use the `physics` key to configure the backend service.

## Baked Objects vs Runtime Objects

Broadly, Devolve splits physics objects into **Baked Objects** and **Runtime Objects**. Most games will use a mixture of both.

**Baked Objects** have physics that is fixed over the lifetime of a single "map". Walls, floors, elevators are generally Baked Objects;
if an object moves, or a player can collide with it, but it's NOT something the player can add or remove, then generally it's a baked object. 

**Runtime Objects** have physics that change during the course of a map. Player characters, projectiles, or *player-created* objects will generally be Runtime Objects.

## Baked Objects

Baked Objects map to the three standard rigid-body types:

- **Static (`colliders` and `heightfield`):** These never move - walls, floors, terrain, trigger zones, etc.
- **Kinematic (`kinematics`):** These move along a fixed path on the server clock, ignoring gravity and forces. They push dynamic objects out of their way without ever slowing down or getting knocked off track. Use these for elevators, spinning blades, and pendulums.
- **Dynamic (`bodies`):** Move under gravity, mass, and forces from tick 0, so players and hazards can knock them around. Use these for pre-placed props like crates, barrels, or balls.

To implement physics for Baked Objects, bundle a binary `.dphys` file in your Build that describes all Baked Objects for your game.
You don't need to create this file by hand; with the Devolve SDK, write a script that defines the `PhysicsScene` for your maps and write the output `.dphys` file to disk:

#### Dart

```dart
import 'dart:io';
import 'package:devolve_core/devolve_core.dart';

void main() {
  const scene = PhysicsScene(
    gravity: Vec3.earthGravity,
    colliders: [
      StaticBox(
        id: 'floor',
        center: Vec3(0.0, -0.5, 0.0),
        halfExtents: Vec3(30.0, 0.5, 30.0),
      ),
      StaticBox(
        id: 'goal_zone',
        center: Vec3(0.0, 1.0, -28.0),
        halfExtents: Vec3(3.0, 2.0, 1.0),
        collision: CollisionKind.trigger,
      ),
    ],
  );

  File('dist/scenes/courtyard.dphys')
    ..createSync(recursive: true)
    ..writeAsBytesSync(scene.toBytes());
}
```

#### TypeScript

```ts
import { writeFileSync, mkdirSync } from 'node:fs';
import {
  ColliderShapeKind,
  CollisionKind,
  encodePhysicsScene,
  type PhysicsScene,
} from 'devolve-sdk';

const scene: PhysicsScene = {
  gravity: [0, -9.81, 0],
  colliders: [
    {
      kind: ColliderShapeKind.Box,
      id: 'floor',
      center: [0, -0.5, 0],
      halfExtents: [30, 0.5, 30],
    },
    {
      kind: ColliderShapeKind.Box,
      id: 'goal_zone',
      center: [0, 1, -28],
      halfExtents: [3, 2, 1],
      collision: CollisionKind.Trigger,
    },
  ],
};

mkdirSync('dist/scenes', { recursive: true });
writeFileSync('dist/scenes/courtyard.dphys', encodePhysicsScene(scene));
```

See [`PhysicsScene` Reference](#physicsscene-reference) at the end of this page for triangle meshes, convex hulls, terrain heightfields, surface `friction` and `restitution`, pre-placed dynamic props (`bodies`), and exact limits.

### Kinematic Baked Objects

Add Kinematic Baked Objects - moving map geometry like elevators, rotating blades, pendulums - under `kinematics` in your `.dphys` script. Unlike dynamic `bodies`, kinematic objects have effectively infinite mass while moving. A player riding an elevator won't weigh it down, and a player hit by a kinematic pendulum gets knocked back without slowing the pendulum down or knocking it out of sync.

The Physics server steps kinematic objects on its own clock using one of three built-in motions:

- **`KinematicMotion.linear`:** Slides an elevator or door back and forth between `position` and `position + offset`.
- **`KinematicMotion.spin`:** Spins a blade or turntable continuously around an `axis` and optional `pivot`.
- **`KinematicMotion.pendulum`:** Swings a hammer or pendulum back and forth around a `pivot` and `axis` by `maxAngle` radians.

`ReactPhysics3D` calculates rider carry and pendulum impacts natively from each kinematic body's velocity and `restitution`. The server also streams every kinematic body's live position and rotation in `physics.sampleBodies()`, so your renderer updates them automatically.

#### Dart

```dart
// Inside PhysicsScene(...) in your build-time .dphys script:
kinematics: const [
  PhysicsKinematic(
    id: 'elevator_1',
    shape: BoxShape(halfExtents: Vec3(2.0, 0.25, 2.0)),
    position: Vec3(0.0, 0.25, -10.0),
    motion: KinematicMotion.linear(
      offset: Vec3(0.0, 6.0, 0.0),
      period: 6.0,
      curve: KinematicCurve.triangle,
    ),
    friction: 0.8,
  ),
  PhysicsKinematic(
    id: 'pendulum_1',
    shape: BoxShape(halfExtents: Vec3(1.2, 0.4, 0.2)),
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
```

#### TypeScript

```ts
// Inside PhysicsScene in your build-time .dphys script:
kinematics: [
  {
    id: 'elevator_1',
    shape: { kind: BodyShapeKind.Box, halfExtents: [2, 0.25, 2] },
    position: [0, 0.25, -10],
    motion: {
      kind: KinematicMotionKind.Linear,
      offset: [0, 6, 0],
      period: 6,
      curve: KinematicCurve.Triangle,
    },
    friction: 0.8,
  },
  {
    id: 'pendulum_1',
    shape: { kind: BodyShapeKind.Box, halfExtents: [1.2, 0.4, 0.2] },
    position: [0, 1.5, 0],
    motion: {
      kind: KinematicMotionKind.Pendulum,
      pivot: [0, 5.5, 0],
      axis: [0, 0, 1],
      maxAngle: 1.05,
      period: 3,
    },
    restitution: 0.9,
  },
],
```

### Loading a `.dphys` scene

A World itself doesn't know anything about physics. It's basically a URI for a lobby, not an actual location or map for a game.
Game clients don't connect to the World, they connect to the managed Physics service:

#### Dart

```dart
final physics = await user.connectPhysics(world);
```

#### TypeScript

```ts
const physics = await user.connectPhysics(world);
```

This opens a WebSocket connection between the client and the managed Physics service for that World.

There is no built-in coordination between clients (unless you implement it yourself over the Relay service or derive transitions from a shared clock).

Whenever a game loads or switches maps, write your client so all connected clients call `physics.loadScene(...)` with that map's `.dphys` file.

The first `loadScene` to reach the server will fetch the `.dphys` file from your Game Build and loads its Baked Objects into the physics service.
On the client-side, the `onScene` listener will fire whenever the scene is loaded.

This is idempotent, so any other client calling `loadScene` with the same `.dphys` scene is a no-op. 

If a new client joins when the Physics service already has a scene loaded for that World, `onScene` will fire immediately. 

When a map changes, clients should wait for `physics.loadScene(...)` to complete before letting players start moving:

#### Dart

```dart
// Request the server to load physics (don't await yet so visuals load in parallel):
final physicsReady = physics.loadScene(
  const PhysicsSceneSource.asset('scenes/courtyard.dphys'),
);

// Load heavy 3D map visuals locally at the same time:
final map = await game.loadMap('courtyard');

// Wait for server acknowledgement before starting gameplay:
await physicsReady;
map.start();
```

#### TypeScript

```ts
import { PhysicsSceneSourceKind } from 'devolve-sdk';

// Request the server to load physics (don't await yet so visuals load in parallel):
const physicsReady = physics.loadScene({
  kind: PhysicsSceneSourceKind.Asset,
  path: 'scenes/courtyard.dphys',
});

// Load heavy 3D map visuals locally at the same time:
const map = await game.loadMap('courtyard');

// Wait for server acknowledgement before starting gameplay:
await physicsReady;
map.start();
```

### Rotating maps and user-created maps

Because scenes live in memory on the physics room rather than on AT Protocol, multi-map games (such as an FPS lobby rotating through maps between rounds) can switch `.dphys` files directly over the open physics connection with zero PDS writes.

Calling `await physics.loadScene(...)` with a different `.dphys` scene swaps in the new map's Baked Objects, gravity, and rules while keeping everyone connected on the same WebSocket, and fires `physics.onScene` on every client (and updates `physics.scene` for late joiners).

Because `loadScene` ignores duplicate calls for the already-active scene, pass `reload: true` (`{ reload: true }` in TypeScript) if you explicitly want to reload the same `.dphys` map between rounds. Reloading clears **both** Baked Objects and any spawned Runtime Objects.

If you set `"physics": {"allowCustomScenes": true}` in `devolve.json`, players can also build custom maps inside your Game Client (even with custom gravity or geometry), upload the `.dphys` file to their own AT Protocol account via `user.uploadPhysicsScene(...)`, and pass that `BlobPhysicsScene` to `physics.loadScene`:

#### Dart

```dart
final source = await user.uploadPhysicsScene(customScene);

final physics = await user.connectPhysics(world);

physics.onScene.listen((next) {
  if (next is AssetPhysicsScene) loadMapVisuals(next.path);
});

await physics.loadScene(source);

// Rotate to another map in memory between rounds (first caller wins, rest no-op):
await physics.loadScene(const PhysicsSceneSource.asset('scenes/station.dphys'));

// Reset movable Baked Objects while staying on the same map:
await physics.loadScene(
  const PhysicsSceneSource.asset('scenes/station.dphys'),
  reload: true,
);
```

#### TypeScript

```ts
const source = await user.uploadPhysicsScene(customScene);

const physics = await user.connectPhysics(world);

physics.onScene((next) => {
  if (next.kind === PhysicsSceneSourceKind.Asset) {
    void loadMapVisuals(next.path);
  }
});

await physics.loadScene(source);

// Rotate to another map in memory between rounds (first caller wins, rest no-op):
await physics.loadScene({
  kind: PhysicsSceneSourceKind.Asset,
  path: 'scenes/station.dphys',
});

// Reset movable Baked Objects while staying on the same map:
await physics.loadScene(
  {
    kind: PhysicsSceneSourceKind.Asset,
    path: 'scenes/station.dphys',
  },
  { reload: true },
);
```

## Runtime Object Physics

The Physics service has no concept of *character* or *projectile*. It thinks in terms of rigid body shapes like *capsule* and *box*, and calculates *velocities* and *impulses*.

To allow a game object to participate in physics, the game client:

1) picks a unique string ID for that entity (such as `'player:${user.did}'` for a player's capsule, or `'snowball_${user.did}_1'` for a projectile),
2) spawns its rigid body on the Physics server
3) steers it with forces or impulses
4) reads its live position back from `physics.sampleBodies()` to render your visual model.

Colliders live purely in memory on the Physics server; nothing from the live simulation is ever written back to an AT Protocol account.

### Restricting Runtime Objects at build time

The Physics system doesn't trust clients to arbitrarily invent their own colliders or speeds. A rogue player, for example, could hack their client to make their character move twice as fast as all others.

To allow players to spawn physics bodies, you need to specify either `prefabs` or `customBodies` in your `.dphys` generator script *at build/publish time*.

By default, `prefabs` is `{}` and `customBodies` is `CustomBodyRules.disabled` (`maxPerPlayer: 0`).

If a client tries to call `physics.spawnPrefab(...)` or `physics.addBody(...)` when the corresponding config value was not set at build time, **the server silently drops the request**.

### Prefabs

`prefabs` are standard objects like `snowball` or `soldier` that clients can spawn by name at runtime.

Each prefab has a fixed shape and mass, plus maximum speed, force, and impulse limits. Prefabs let players choose from a fixed set of different characters with different physics - soldier, scout, heavy, etc.

At runtime, clients only pass the prefab name, a body `id`, a `position`, an optional `rotation`, and an optional initial `velocity` or `impulse`. Each prefab also caps how many active copies one player DID can own at once (`maxPerPlayer`, counted per prefab name).

There are two kinds of prefabs:

- **Dynamic prefabs:** Move with gravity, impulses, and collisions; this is the default (`PhysicsPrefab(...)` in Dart, `motion: BodyMotion.Dynamic` in TypeScript). Use these for player capsules, projectiles, grenades, or crates.
- **Fixed prefabs:** Stay completely still once placed (`PhysicsPrefab.fixed(...)` in Dart, `motion: BodyMotion.Fixed` in TypeScript). Baked Objects can't change at runtime, so fixed prefabs are how you support Fortnite-style building without letting clients delete the map's floor. They block dynamic bodies, accept a `rotation` quaternion on spawn, count toward `maxPerPlayer`, and stream in `physics.sampleBodies()` like every other Runtime Object.

#### 1. Defining `prefabs` at build time

Write & run a script before `devolve publish` to bake your prefab templates into your `.dphys` file:

##### Dart

```dart
// tool/build_physics.dart (runs before `devolve publish`):
import 'dart:io';
import 'package:devolve_core/devolve_core.dart';

void main() {
  const scene = PhysicsScene(
    gravity: Vec3.earthGravity,
    prefabs: {
      'soldier': PhysicsPrefab(
        shape: CapsuleShape(radius: 0.35, height: 1.8),
        mass: 75.0,
        friction: 0.5,
        restitution: 0.0,
        lockRotation: true,
        maxSpeed: 8.5,
        maxForce: 1800.0,
        maxImpulse: 400.0,
        maxPerPlayer: 1,
      ),
      'snowball': PhysicsPrefab(
        shape: SphereShape(radius: 0.15),
        mass: 0.4,
        maxPerPlayer: 4,
      ),
      'wood_wall': PhysicsPrefab.fixed(
        shape: BoxShape(halfExtents: Vec3(1.5, 1.5, 0.15)),
        maxPerPlayer: 8,
      ),
    },
    colliders: [
      StaticBox(
        id: 'floor',
        center: Vec3(0.0, -0.5, 0.0),
        halfExtents: Vec3(30.0, 0.5, 30.0),
      ),
    ],
  );

  File('dist/scenes/courtyard.dphys')
    ..createSync(recursive: true)
    ..writeAsBytesSync(scene.toBytes());
}
```

##### TypeScript

```ts
// scripts/build-physics.ts (runs before `devolve publish`):
import { mkdirSync, writeFileSync } from 'node:fs';
import {
  BodyMotion,
  BodyShapeKind,
  ColliderShapeKind,
  encodePhysicsScene,
  type PhysicsScene,
} from 'devolve-sdk';

const scene: PhysicsScene = {
  gravity: [0, -9.81, 0],
  prefabs: {
    soldier: {
      shape: { kind: BodyShapeKind.Capsule, radius: 0.35, height: 1.8 },
      mass: 75,
      friction: 0.5,
      restitution: 0,
      lockRotation: true,
      maxSpeed: 8.5,
      maxForce: 1800,
      maxImpulse: 400,
      maxPerPlayer: 1,
    },
    snowball: {
      shape: { kind: BodyShapeKind.Sphere, radius: 0.15 },
      mass: 0.4,
      maxPerPlayer: 4,
    },
    wood_wall: {
      shape: { kind: BodyShapeKind.Box, halfExtents: [1.5, 1.5, 0.15] },
      motion: BodyMotion.Fixed,
      maxPerPlayer: 8,
    },
  },
  colliders: [
    {
      kind: ColliderShapeKind.Box,
      id: 'floor',
      center: [0, -0.5, 0],
      halfExtents: [30, 0.5, 30],
    },
  ],
};

mkdirSync('dist/scenes', { recursive: true });
writeFileSync('dist/scenes/courtyard.dphys', encodePhysicsScene(scene));
```

#### 2. Spawning and steering prefabs at runtime

This code runs in the Game Client after `user.connectPhysics(world)` and `physics.loadScene(...)`.

Each runtime body needs a unique `id` of 1 to 64 characters matching `[A-Za-z0-9._:-]`. That `id` can't match any static collider ID in your `.dphys` file. A pattern like `'player:${user.did}'` works well for characters. When `spawnPrefab` succeeds, the server binds that body to the caller's verified AT Protocol DID. No other player can move, overwrite, or delete it.

Calling `physics.spawnPrefab` again with an `id` and prefab you already own replaces your body at the new `position`. This lets you respawn a player cleanly without counting against `maxPerPlayer` twice.

If a player loses their connection, the server clears their held `setForce` right away so floor friction brings their character to a stop. Their bodies stay in place during the 15-second reconnect window, and are removed if they call `physics.leave()` or fail to reconnect in time.

Once a dynamic body is spawned, steer it with forces or impulses while the server enforces your `.dphys` limits:

| Method | What it does |
| --- | --- |
| **`physics.setForce(id, force)`** | Pushes the body with a world-space force in Newtons on every tick, clamped to `maxForce`. Self-propulsion stops accelerating once the body hits `maxSpeed` in that direction, without canceling faster knockback from collisions, slopes, or pendulums. |
| **`physics.clearForce(id)`** | Stops pushing so floor friction slows the body naturally, or lets it keep sliding on `friction: 0` ice. |
| **`physics.applyImpulse(id, impulse)`** | Applies a one-shot world-space impulse, clamped to `maxImpulse`. This changes velocity by `impulse / mass`, so `[0, 360, 0]` on a 75 kg body gives a 4.8 m/s jump. |
| **`physics.removeBody(id)`** | Deletes a Runtime Object you own from the simulation. |

##### Dart

```dart
// Runs at runtime in the Game Client:
final physics = await user.connectPhysics(world);
await physics.loadScene(
  const PhysicsSceneSource.asset('scenes/courtyard.dphys'),
);

final myBodyId = 'player:${user.did}';
await physics.spawnPrefab(
  'soldier',
  id: myBodyId,
  position: const Vec3(0.0, 1.0, 0.0),
);

onMoveAxesChanged((dirX, dirZ, sprinting) {
  if (dirX == 0 && dirZ == 0) {
    unawaited(physics.clearForce(myBodyId));
    return;
  }
  final thrust = sprinting ? 1800.0 : 1100.0;
  unawaited(physics.setForce(myBodyId, Vec3(dirX * thrust, 0.0, dirZ * thrust)));
});

onJumpPressed(() {
  unawaited(physics.applyImpulse(myBodyId, const Vec3(0.0, 360.0, 0.0)));
});

var shotSeq = 0;

onThrowPressed((origin, impulse) {
  final id = 'snowball_${user.did}_${++shotSeq}';
  unawaited(
    physics.spawnPrefab(
      'snowball',
      id: id,
      position: origin,
      impulse: impulse,
    ),
  );
  Timer(const Duration(seconds: 4), () => unawaited(physics.removeBody(id)));
});

onBuildWallPressed((pos, rot) {
  unawaited(
    physics.spawnPrefab(
      'wood_wall',
      id: 'wall_${user.did}_${++shotSeq}',
      position: pos,
      rotation: rot,
    ),
  );
});
```

##### TypeScript

```ts
// Runs at runtime in the Game Client:
import { PhysicsSceneSourceKind } from 'devolve-sdk';

const physics = await user.connectPhysics(world);
await physics.loadScene({
  kind: PhysicsSceneSourceKind.Asset,
  path: 'scenes/courtyard.dphys',
});

const myBodyId = `player:${user.did}`;
await physics.spawnPrefab('soldier', {
  id: myBodyId,
  position: [0, 1, 0],
});

onMoveAxesChanged((dirX, dirZ, sprinting) => {
  if (dirX === 0 && dirZ === 0) {
    void physics.clearForce(myBodyId);
    return;
  }
  const thrust = sprinting ? 1800 : 1100;
  void physics.setForce(myBodyId, [dirX * thrust, 0, dirZ * thrust]);
});

onJumpPressed(() => {
  void physics.applyImpulse(myBodyId, [0, 360, 0]);
});

let shotSeq = 0;

onThrowPressed((origin, impulse) => {
  const id = `snowball_${user.did}_${++shotSeq}`;
  void physics.spawnPrefab('snowball', {
    id,
    position: origin,
    impulse,
  });
  setTimeout(() => void physics.removeBody(id), 4000);
});

onBuildWallPressed((position, rotation) => {
  void physics.spawnPrefab('wood_wall', {
    id: `wall_${user.did}_${++shotSeq}`,
    position,
    rotation,
  });
});
```

### Custom bodies (`customBodies` and `physics.addBody`)

If `customBodies` is specified, players can register their own physics objects as long as they comply with your predetermined `CustomBodyRules` limits.

Leave `customBodies` disabled if fixed `prefabs` are enough for your game. Only enable it when clients need to pick their own shapes, sizes, or weights at runtime; for example, customizable avatars or player-built vehicles.

#### 1. Defining `customBodies` at build time

Add `CustomBodyRules` to your `.dphys` generator script before running `devolve publish`:

##### Dart

```dart
// tool/build_physics.dart (runs before `devolve publish`):
import 'dart:io';
import 'package:devolve_core/devolve_core.dart';

void main() {
  const scene = PhysicsScene(
    gravity: Vec3.earthGravity,
    customBodies: CustomBodyRules(
      maxPerPlayer: 1,
      minExtent: 0.25,
      maxExtent: 1.5,
      minMass: 50.0,
      maxMass: 120.0,
      maxSpeed: 8.5,
      maxForce: 1800.0,
      maxImpulse: 400.0,
    ),
    colliders: [
      StaticBox(
        id: 'floor',
        center: Vec3(0.0, -0.5, 0.0),
        halfExtents: Vec3(30.0, 0.5, 30.0),
      ),
    ],
  );

  File('dist/scenes/courtyard.dphys')
    ..createSync(recursive: true)
    ..writeAsBytesSync(scene.toBytes());
}
```

##### TypeScript

```ts
// scripts/build-physics.ts (runs before `devolve publish`):
import { mkdirSync, writeFileSync } from 'node:fs';
import {
  ColliderShapeKind,
  encodePhysicsScene,
  type PhysicsScene,
} from 'devolve-sdk';

const scene: PhysicsScene = {
  gravity: [0, -9.81, 0],
  customBodies: {
    maxPerPlayer: 1,
    minExtent: 0.25,
    maxExtent: 1.5,
    minMass: 50,
    maxMass: 120,
    maxSpeed: 8.5,
    maxForce: 1800,
    maxImpulse: 400,
  },
  colliders: [
    {
      kind: ColliderShapeKind.Box,
      id: 'floor',
      center: [0, -0.5, 0],
      halfExtents: [30, 0.5, 30],
    },
  ],
};

mkdirSync('dist/scenes', { recursive: true });
writeFileSync('dist/scenes/courtyard.dphys', encodePhysicsScene(scene));
```

Every `CustomBodyRules` field sets a server-enforced limit on `physics.addBody(...)`:

| Field | Default | Allowed range | What the server checks |
| --- | --- | --- | --- |
| **`maxPerPlayer`** | `1` in Dart; `0` when omitted | `0..64` | Maximum active `addBody` bodies a player DID can own at once. All dynamic bodies in a room also share the global 64-body cap. |
| **`minExtent` / `maxExtent`** | `0.1` / `2.5` m | `0.01..50.0` m | Bounds sphere `radius`, every box `halfExtents` axis, capsule `radius` and `height / 2`, and half of each convex bounding-box axis. |
| **`minMass` / `maxMass`** | `1.0` / `500.0` kg | `0.01..10,000.0` kg | Allowed mass range so a client can't spawn a 10,000 kg battering ram. |
| **`maxSpeed`** | `25.0` m/s | `0.01..200.0` m/s | Self-propulsion speed ceiling when pushing with `physics.setForce(...)`; impacts can still knock a body faster. |
| **`maxForce`** | `2000.0` N | `0.01..100,000.0` N | Hard force ceiling enforced on `physics.setForce(...)`. |
| **`maxImpulse`** | `500.0` N*s | `0.01..10,000.0` N*s | Hard impulse ceiling enforced on `physics.applyImpulse(...)`. |

#### 2. Spawning custom bodies at runtime

Custom bodies work just like prefabs at runtime. They use the same DID ownership rules, respawn-in-place behavior, disconnect cleanup, and `setForce` / `clearForce` / `applyImpulse` / `removeBody` calls:

##### Dart

```dart
// Runs at runtime in the Game Client:
await physics.addBody(
  id: 'player:${user.did}',
  shape: const CapsuleShape(radius: 0.4, height: 1.9),
  position: const Vec3(0.0, 1.0, 0.0),
  mass: 85.0,
  friction: 0.5,
  restitution: 0.0,
  lockRotation: true,
);
```

##### TypeScript

```ts
// Runs at runtime in the Game Client:
import { BodyShapeKind } from 'devolve-sdk';

await physics.addBody({
  id: `player:${user.did}`,
  shape: { kind: BodyShapeKind.Capsule, radius: 0.4, height: 1.9 },
  position: [0, 1, 0],
  mass: 85,
  friction: 0.5,
  restitution: 0,
  lockRotation: true,
});
```

## Coupling to Your Renderer and Game Logic

With Baked Objects loaded on the server and Runtime Objects moving in memory, you can hook the physics stream up to your 3D renderer and game state.

### Interpolating 20 Hz updates in your render loop

To keep server CPU predictable, the Physics server ticks `ReactPhysics3D` and broadcasts snapshots at a fixed 20 Hz. We may raise this or offer 60 Hz tiers in the future.

Browsers render at 60 to 120 fps, so snapping meshes straight to 20 Hz snapshots will look stuttery. Call `physics.sampleBodies()` inside your render loop instead. The SDK interpolates positions and quaternion rotations between the last two snapshots for you.

Snapshots leave out immovable Baked Objects like `colliders` and `heightfield` since they never move. Draw your map's `.glb` geometry once when the scene loads. Kinematic Baked Objects, movable `bodies`, and Runtime Objects all appear in `physics.sampleBodies()`. When a Runtime Object is removed by `removeBody` or a player disconnect, its ID drops out of `sampleBodies()`, telling your renderer to remove that mesh.

#### Dart

```dart
void onAnimationFrame() {
  final bodies = physics.sampleBodies();
  for (final entry in bodies.entries) {
    final mesh = getOrCreateBodyMesh(entry.key);
    final pose = entry.value;
    mesh.setPosition(pose.x, pose.y, pose.z);
    mesh.setQuaternion(pose.qx, pose.qy, pose.qz, pose.qw);
  }
  removeMeshesNotIn(bodies.keys);
}
```

#### TypeScript

```ts
function renderFrame() {
  const bodies = physics.sampleBodies();
  for (const [id, pose] of Object.entries(bodies)) {
    const mesh = getOrCreateBodyMesh(id);
    mesh.position.set(pose.position[0], pose.position[1], pose.position[2]);
    mesh.quaternion.set(
      pose.rotation[0],
      pose.rotation[1],
      pose.rotation[2],
      pose.rotation[3],
    );
  }
  removeMeshesNotIn(Object.keys(bodies));

  requestAnimationFrame(renderFrame);
}
requestAnimationFrame(renderFrame);
```

### Handling collisions, triggers, and player presence

Listen to the event streams on `physics` to trigger sound effects, HUD updates, and local gameplay:

- **`physics.onCollision`** fires when two bodies start touching (`CollisionKind.contact`) or when a body enters a trigger volume (`CollisionKind.trigger`, like `'goal_zone'`).
- **`physics.onJoin`**, **`physics.onLeave`**, and **`physics.participants`** track which verified player DIDs are in the room.
- **`physics.onSnapshot`** gives you raw 20 Hz snapshots (`tick`, `serverTimeMs`, `participants`, `bodies`, `collisions`) when game logic needs exact ticks instead of interpolated frames.

#### Dart

```dart
physics.onCollision.listen((event) {
  if (event.kind == CollisionKind.trigger && event.involves('goal_zone')) {
    showGoalBanner(event.bodyA, event.bodyB);
    return;
  }
  if (event.kind == CollisionKind.contact) {
    for (final id in [event.bodyA, event.bodyB]) {
      if (id.startsWith('snowball_${user.did}_')) {
        unawaited(physics.removeBody(id));
        playSplashEffect(id);
      }
    }
  }
});

physics.onLeave.listen((did) => clearPlayerHud(did));
```

#### TypeScript

```ts
import { CollisionKind } from 'devolve-sdk';

const stopCollisions = physics.onCollision((event) => {
  if (
    event.kind === CollisionKind.Trigger &&
    (event.bodyA === 'goal_zone' || event.bodyB === 'goal_zone')
  ) {
    showGoalBanner(event.bodyA, event.bodyB);
    return;
  }
  if (event.kind === CollisionKind.Contact) {
    for (const id of [event.bodyA, event.bodyB]) {
      if (id.startsWith(`snowball_${user.did}_`)) {
        void physics.removeBody(id);
        playSplashEffect(id);
      }
    }
  }
});

const stopLeaves = physics.onLeave((did) => clearPlayerHud(did));
```

## Combining Realtime Physics with Relay

### When you need Relay alongside Physics

If you only call `user.connectPhysics(world)`, no Relay room runs on the server at all.

Simple physics games like marble races or bumper arenas often don't need Relay. The Physics connection already gives every client player presence (`physics.participants`, `onJoin`, `onLeave`), a shared server clock (`snapshot.serverTimeMs`), 20 Hz rigid-body poses, `onCollision` events, respawning via `spawnPrefab` or `addBody`, and `onScene` map notifications.

`PhysicsWorldModule` only simulates rigid bodies; it doesn't pass custom messages between players. When your game needs extra state, call `user.connectRelay(world)` on the same `World` alongside `connectPhysics(world)`. Connecting to both on the same `World` still counts as one World toward your [Managed Realtime quotas](/docs/limits/).

Use Relay for things rigid bodies don't carry:

- **Match state:** Scoreboards, multi-hit HP numbers, team assignments, chat, and round-end screens.
- **Extra visual state:** Character capsules usually lock rotation so they stay upright on slopes. Send camera aim angles, crouch or reload animations, equipped weapons, and hitscan tracers over Relay.
- **Late-joiner sync:** Whisper current scores and round state to newcomers with `relay.sendTo(did, ...)`.

### Timed rounds and map rotation

Say you're building an FPS with three maps on a 3-minute timer. You don't need a Physics leader to run the clock or trigger map swaps.

Compute the current round index and intermission state directly from `snap.serverTimeMs` on a fixed `roundMs + intermissionMs` cycle. Every client hits round end at the same time and calls `await physics.loadScene(...)` together. The first request loads the next `.dphys` map immediately with no leader failover delay, and the rest become no-ops.

Listen to `physics.onScene` so every player, including late joiners, loads visuals and spawns their character capsule only after the server loads the new map. Players broadcast hits, kills, and aim angles over Relay. When someone joins on `relay.onJoin`, the earliest player (`relay.participants.first == user.did`) can whisper them the current scores via `relay.sendTo`.

#### Dart

```dart
const maps = [
  'scenes/courtyard.dphys',
  'scenes/station.dphys',
  'scenes/outpost.dphys',
];
const roundMs = 180000;
const intermissionMs = 5000;
const cycleMs = roundMs + intermissionMs;

var activeRound = -1;
var inIntermission = false;

final physics = await user.connectPhysics(world);
final relay = await user.connectRelay<Map<String, dynamic>>(world);

physics.onScene.listen((next) async {
  if (next is AssetPhysicsScene) {
    inIntermission = false;
    resetScores();
    await loadMapVisuals(next.path);
    await spawnPlayerCapsule(physics, next.path);
  }
});

relay.onJoin.listen((joinedDid) {
  if (relay.participants.first == user.did) {
    relay.sendTo(joinedDid, {
      'type': 'sync_scores',
      'scores': currentScores,
    });
  }
});

relay.onMessage.listen((event) {
  final msg = event.message;
  if (msg['type'] == 'sync_scores' && event.isDirect) {
    applyScores(msg['scores']);
  }
});

physics.onSnapshot.listen((snap) async {
  final serverMs = snap.serverTimeMs;
  final roundIndex = serverMs ~/ cycleMs;
  final elapsedInCycle = serverMs % cycleMs;

  if (roundIndex != activeRound) {
    activeRound = roundIndex;
    inIntermission = false;
    await physics.loadScene(
      PhysicsSceneSource.asset(maps[roundIndex % maps.length]),
    );
  }
  if (!inIntermission && elapsedInCycle >= roundMs) {
    inIntermission = true;
    showIntermissionScoreboard(currentScores);
  }
});
```

#### TypeScript

```ts
import { PhysicsSceneSourceKind } from 'devolve-sdk';

const maps = [
  'scenes/courtyard.dphys',
  'scenes/station.dphys',
  'scenes/outpost.dphys',
];
const roundMs = 180_000;
const intermissionMs = 5_000;
const cycleMs = roundMs + intermissionMs;

let activeRound = -1;
let inIntermission = false;

const physics = await user.connectPhysics(world);
const relay = await user.connectRelay(world);

physics.onScene(async (next) => {
  if (next.kind === PhysicsSceneSourceKind.Asset) {
    inIntermission = false;
    resetScores();
    await loadMapVisuals(next.path);
    await spawnPlayerCapsule(physics, next.path);
  }
});

relay.onJoin((joinedDid) => {
  if (relay.participants[0] === user.did) {
    void relay.sendTo(joinedDid, {
      type: 'sync_scores',
      scores: currentScores,
    });
  }
});

relay.onMessage((event) => {
  const msg = event.message as {
    type?: string;
    scores?: Record<string, number>;
  };
  if (msg.type === 'sync_scores' && event.isDirect) {
    applyScores(msg.scores);
  }
});

physics.onSnapshot(async (snap) => {
  const serverMs = snap.serverTimeMs;
  const roundIndex = Math.floor(serverMs / cycleMs);
  const elapsedInCycle = serverMs % cycleMs;

  if (roundIndex !== activeRound) {
    activeRound = roundIndex;
    inIntermission = false;
    await physics.loadScene({
      kind: PhysicsSceneSourceKind.Asset,
      path: maps[roundIndex % maps.length],
    });
  }
  if (!inIntermission && elapsedInCycle >= roundMs) {
    inIntermission = true;
    showIntermissionScoreboard(currentScores);
  }
});
```

### When you can't trust clients

`/physics` and `/wasm` run as separate channels on the server; they don't share collision events or body state. Any connected player can call `loadScene`. When `"allowCustomScenes": false` is set in `devolve.json`, clients can only load `.dphys` assets from your signed Game Build. Even then, a modified client can still call `loadScene` early or fake Relay packets.

If your game can't trust clients to decide hits, damage, round timers, or map swaps, run that referee logic in a [Custom WebAssembly](/docs/custom-wasm/) module or your own server. Leave `"allowCustomScenes": false` unless your game has a level editor where players upload custom maps to their AT Protocol accounts.

## `PhysicsScene` Reference

A serialized `.dphys` file has a 4 MiB size cap and a 65,536 mesh-triangle budget across all `trimesh` and `convex` shapes. All object IDs in `colliders`, `bodies`, `kinematics`, and `prefabs` must be unique and match `[A-Za-z0-9._:-]{1,64}`.

### Top-level `PhysicsScene` fields

| Field | Default | Limit / Purpose |
| --- | --- | --- |
| **`gravity`** | `(0, -9.81, 0)` | 3D gravity vector; axes run from `-50` to `50` m/s². Use `(0, 0, 0)` for top-down or zero-G worlds. |
| **`colliders`** | `[]` | Up to 256 immovable shapes or trigger zones baked into the map. |
| **`kinematics`** | `[]` | Up to 32 moving kinematic Baked Objects; shares the 64-body cap with `bodies` and Runtime Objects. |
| **`heightfield`** | `null` | Optional `PhysicsHeightfield` terrain grid, up to `64 x 64` cells. |
| **`bodies`** | `[]` | Movable props placed in the map at tick 0; shares the 64-body cap with `kinematics` and Runtime Objects. |
| **`prefabs`** | `{}` | Up to 16 named `PhysicsPrefab` templates spawned via `physics.spawnPrefab(...)`. |
| **`customBodies`** | Disabled (`maxPerPlayer: 0`) | `CustomBodyRules` bounds for custom bodies spawned via `physics.addBody(...)`. |

### Immovable Baked Objects (`colliders` and `heightfield`)

Static colliders stay fixed until another `.dphys` scene loads, so snapshots leave them out:

- **`StaticBox`** (`ColliderShapeKind.Box`): `id`, `center`, `halfExtents` (`0.01..5000` m per axis).
- **`StaticSphere`** (`ColliderShapeKind.Sphere`): `id`, `center`, `radius` (`0.01..5000` m).
- **`StaticCapsule`** (`ColliderShapeKind.Capsule`): `id`, `base`, `top`, `radius` (`0.01..5000` m).
- **`StaticTrimesh`** (`ColliderShapeKind.Trimesh`): `id`, `vertices` (finite `Float32` XYZ triples), `indices` (zero-based `Uint32` triangle indices), optional `position` offset.
- **`StaticConvex`** (`ColliderShapeKind.Convex`): `id`, `vertices` (at least 4 points / 12 floats), optional `indices`, optional `position`.
- **`friction` and `restitution`:** Available on static `colliders`, `heightfield`, and `kinematics`. `friction` runs from `0.0` to `2.0` (`0.5` default) and `restitution` runs from `0.0` to `1.0` (`0.3` default). Use `friction: 0.0` for ice floors or slippery walls, and raise `restitution` for bouncier surfaces.
- **`collision`:** Set `CollisionKind.contact` (default) for solid geometry, or `CollisionKind.trigger` for overlap zones that emit `physics.onCollision` events without blocking bodies.
- **`PhysicsHeightfield` (`heightfield`):** `cellsX` (`1..64`), `cellsZ` (`1..64`), `cellSize` (`0..1000`), row-major `heights` (`Float32` array of `(cellsX + 1) * (cellsZ + 1)` points), optional `friction`, and optional `restitution`.

#### Dart

```dart
final ramp = StaticTrimesh(
  id: 'ramp',
  vertices: Float32List.fromList([-2, 0, 0, 2, 0, 0, 2, 1, -4, -2, 1, -4]),
  indices: Uint32List.fromList([0, 1, 2, 0, 2, 3]),
);

const barrel = PhysicsBody(
  id: 'barrel_1',
  position: Vec3(2.0, 1.0, -3.0),
  shape: CapsuleShape(radius: 0.35, height: 1.0),
  mass: 12.0,
  control: BodyControl.anyone(),
);
```

#### TypeScript

```ts
const ramp = {
  kind: ColliderShapeKind.Trimesh,
  id: 'ramp',
  vertices: new Float32Array([-2, 0, 0, 2, 0, 0, 2, 1, -4, -2, 1, -4]),
  indices: new Uint32Array([0, 1, 2, 0, 2, 3]),
};

const barrel = {
  id: 'barrel_1',
  position: [2, 1, -3] as const,
  shape: { kind: BodyShapeKind.Capsule, radius: 0.35, height: 1.0 },
  mass: 12,
  control: { kind: BodyControlKind.Anyone },
};
```

### Kinematic Baked Objects (`kinematics` and `PhysicsKinematic`)

Each `PhysicsKinematic` takes an `id`, a convex `PhysicsBodyShape`, `position`, optional `rotation`, a `KinematicMotion`, `friction` (`0..2`, default `0.5`), `restitution` (`0..1`, default `0.3`), and `collision`:

- **`KinematicMotion.linear` (`KinematicMotionKind.Linear`):** `offset`, `period` (`0.2..300` s), optional `phase` (`0..1`), and `curve` (`KinematicCurve.sine` or `KinematicCurve.triangle`).
- **`KinematicMotion.spin` (`KinematicMotionKind.Spin`):** `axis`, `period` (`0.2..300` s), optional world `pivot`, and optional `phase` (`0..1`).
- **`KinematicMotion.pendulum` (`KinematicMotionKind.Pendulum`):** `pivot`, `axis`, `maxAngle` (`0.01..pi` rad), `period` (`0.2..300` s), and optional `phase` (`0..1`).

### Movable Baked Objects (`bodies` and `PhysicsBody`)

Use `bodies` for dynamic props sitting in the level at tick 0, like crates or barrels. Each `PhysicsBody` takes a **`PhysicsBodyShape`** (`SphereShape`, `BoxShape`, `CapsuleShape`, or `ConvexShape`). Radii and half-extents must stay in `0.01..50.0` m, and capsule height can go up to `100.0` m:

- **Material and pose:** `position`, `mass` (`0.01..10,000` kg, default `1.0`), `restitution` (`0..1`, default `0.3`), `friction` (`0..2`, default `0.5`), and `lockRotation` (`false` default).
- **`control` (`BodyControl`):** `BodyControl.none()` moves only via gravity and collisions. `BodyControl.anyone()` lets any player steer it. `BodyControl.player(did)` locks control to that DID.
- **Initial motion and cleanup:** Optional `maxSpeed` (`0.01..200.0` m/s), `maxForce` (`0.01..100,000.0` N), `maxImpulse` (`0.01..10,000.0` N*s), initial `velocity`, initial `impulse`, and `despawnOnLeave` (`false` default).

### Runtime Object rules (`prefabs` and `customBodies`)

These build-time rules decide what clients can spawn at runtime:

- **`PhysicsPrefab` (`prefabs`):** Fixed templates spawned with `physics.spawnPrefab(name, ...)`. Dynamic prefabs (`PhysicsPrefab(...)` / `BodyMotion.Dynamic`) lock down `shape`, `mass`, `restitution`, `friction`, `lockRotation`, `maxSpeed`, `maxForce` (`2000.0` N default), `maxImpulse`, and per-player `maxPerPlayer` (`0..64`, default `1`). Fixed prefabs (`PhysicsPrefab.fixed(...)` / `BodyMotion.Fixed`) ignore force and impulse inputs while enforcing `restitution`, `friction`, and `maxPerPlayer`.
- **`CustomBodyRules` (`customBodies`):** Bounds checked whenever a client calls `physics.addBody(...)`:
  - `maxPerPlayer`: `0..64`; set `0` or `CustomBodyRules.disabled` to block `addBody`
  - `minExtent` / `maxExtent`: `0.1` / `2.5` defaults, allowed `0.01..50.0` m
  - `minMass` / `maxMass`: `1.0` / `500.0` defaults, allowed `0.01..10,000.0` kg
  - `maxSpeed`: `25.0` default, allowed `0.01..200.0` m/s
  - `maxForce`: `2000.0` default, allowed `0.01..100,000.0` N
  - `maxImpulse`: `500.0` default, allowed `0.01..10,000.0` N*s
