---
title: World Runtime
description: How Devolve hosts multi-tenant WorldInstances, runs ReactPhysics3D physics in-process across Worlds, isolates Wasm workers, and separates runtime code from the Game Authority.
---

A [World](/docs/worlds/) is a persistent AT Protocol record in its creator's
repository. It exists even when nobody is connected and no server is running.

When the first player connects to a World's capability route (`/relay/<hostDid>/<rkey>`, `/physics/<hostDid>/<rkey>`, `/wasm/<hostDid>/<rkey>`, or default `/play/<hostDid>/<rkey>`), the runtime wakes a
live **`WorldInstance`** in memory and attaches the matching **`WorldModule`** to handle
events for that channel. When everyone leaves and the idle timer expires, the
runtime disposes of the `WorldInstance` while the World definition and any saved
[World State](/docs/updating-world-state/) remain intact.

## How the server stack fits together

`RealtimeServer` handles HTTP upgrades, authentication and admission before
handing each verified WebSocket connection to the live `WorldInstance`:

```text
RealtimeServer          WebSocket upgrade, play-ticket verification, PDS definition & invite checks
  └── WorldSupervisor   Active WorldInstance registry, capacity quotas and 5-minute idle teardown
        └── WorldInstance   One live World in memory: slots 1..64, 15s reconnect grace, rate limits
              └── WorldModule   Pluggable live logic for that World channel
                    ├── RelayWorldModule     Built-in native Dart Relay service (`/relay/...`)
                    ├── PhysicsWorldModule   Multiplayer physics rules & 20 Hz snapshots (`/physics/...`)
                    │     └── PhysicsBackend  React3dPhysicsBackend (C++ FFI) or KinematicBackend (tests)
                    ├── WasmWorldAuthority   Sandboxed .wasm module in devolve-wasm-host (`/wasm/...`)
                    └── Custom Dart class    Self-hosted Dart server logic
```

Each layer has one job:

| Component | Responsibility |
| --- | --- |
| **`RealtimeServer`** | Verifies single-use play tickets, fetches `gg.devolve.world` from the World owner's PDS, checks expiry, `inviteHash`, `allowedDids` and moderation blocks, and reserves a slot before upgrading the WebSocket. |
| **`WorldSupervisor`** | Tracks all active `WorldInstance`s on the host, enforces machine-wide instance and slot limits, drives the simulation clock and reaps instances that remain empty past `idleTtl` (5 minutes by default). |
| **`WorldInstance`** | Manages live WebSocket transports for one World. Assigns compact player slots (`1..64`), holds a disconnected player's slot open during `resumeGrace` (15 seconds by default), enforces per-player frame size (`64 KiB`) and inbound rate limits (`30 msg/s` for Relay and Wasm, `120 msg/s` for Physics, and `8 KiB/s` in `MultiplayerRuntime`), and routes outbound frames via `WorldSink`. |
| **`WorldModule`** | Receives slot lifecycle and input callbacks from `WorldInstance` and emits outbound frames or kicks through `WorldSink`. |

## `WorldInstance` vs. `WorldModule`

`WorldInstance` is deliberately zero-opinion about gameplay and wire formats. It
never parses JSON payloads or assigns special privileges to slot `1` or the
World owner. Because player slots fit in `1..64`, `WorldInstance` can address
any combination of recipients - everyone, a single player, or everyone except the
sender - using a 64-bit `SlotMask`.

If a player's connection drops unexpectedly, `WorldInstance` keeps their slot
reserved for the reconnect grace window and notifies the module via
`onDisconnect(slot)`. When the same verified DID reconnects in time,
`WorldInstance` swaps in the new socket and calls `onReconnect(slot)` so the
module can send a catch-up snapshot. Leaving cleanly (WebSocket close `1000`) or
outlasting the grace window frees the slot and calls `onLeave(slot)`.

`WorldModule` is the Dart interface that runs inside a `WorldInstance`:

```dart
abstract interface class WorldSink {
  void send(Uint8List bytes, {SlotMask targets = SlotMask.all});
  void kick(int slot, [String reason = 'Removed by module']);
}

abstract interface class WorldModule {
  int get capacity;
  int get tick;
  double get elapsed;

  void attachSink(WorldSink sink);
  void onJoin(int slot, String peerId);
  void onReconnect(int slot);
  void onDisconnect(int slot);
  void onLeave(int slot);
  void onInput(int slot, Uint8List bytes);
  void update(double seconds);
  void dispose();
}
```

### `WorldModule` is not the Game Authority

Devolve keeps live server execution distinct from AT Protocol identity:

- **`WorldModule`** is the **code** processing live connections inside a
  `WorldInstance`. A `WorldModule` might be completely non-authoritative, like
  the managed Relay service, or it might enforce strict chess rules.
- **Game Authority** (`game.authority`) is the **AT Protocol account** managed
  by the private `node authority` service ([credential custody](/docs/self-hosting/#game-authority-and-moderation-services)),
  which stores private Wasm `on_restore` checkpoints in `authority.db` and
  commits official game records to the Game Authority's PDS repository.

Keeping the two separate means a non-authoritative Relay service never needs
authority credentials, and player-hosted or publisher-hosted servers can run a
`WorldModule` without gaining write access to the Game Authority's repository.

## Composable capability routing

On `apps/multiplayer_runtime`, Relay, Realtime Physics, and Custom Wasm share the
same play-ticket verification, World record admission checks, and `WorldInstance`
slot management, while exposing separate capability paths (`/relay/<hostDid>/<rkey>`,
`/physics/<hostDid>/<rkey>`, `/wasm/<hostDid>/<rkey>`, plus backwards-compatible
`/play/<hostDid>/<rkey>`). A single game release can declare multiple services
and open multiple channels concurrently on the same World without double-counting
against per-DID or per-Game World quotas.

| Capability | `RelayWorldModule` (`/relay/...`) | `PhysicsWorldModule` (`/physics/...`) | `WasmWorldAuthority` (`/wasm/...`) |
| --- | --- | --- | --- |
| **Game build requirement** | Always available when Realtime is enabled | `"services": ["physics"]` (`.dphys` scene loading + 20 Hz SDK) | `"services": ["stateless-worker", "stateful-worker"]` + CID-verified `.wasm` |
| **Where it runs** | In-process in the Dart runtime | In-process C++ `ReactPhysics3D` via `dart:ffi` (`PhysicsBackend`), zero child processes | Isolated `devolve-wasm-host` child process (Wasmtime + OS sandbox) |
| **What it does** | Tracks join-ordered `participants`, verifies sender DIDs on `0xff` broadcasts and `0xfe` direct messages (`<= 1,023 B`), forwards legacy binary frames | Verifies/caches `.dphys` scenes by `(did, cid)`, enforces per-DID rules & clamps, steps 3D colliders at 20 Hz, broadcasts poses | Runs custom `on_step` game logic over the [Wasm worker ABI](/docs/worker-abi/) |
| **Authority service** | Not used (clients persist state to their own PDS repos if needed) | Not used | Stores private `on_restore` checkpoints in `authority.db`, writes custom authority records, and dispatches approved HTTP calls via `node authority` |
| **Quota budget** | Counts toward `REALTIME_MAX_SESSIONS` and `REALTIME_MAX_CAPACITY` | Same World budget as Relay (no Wasm instance slot) | Also counts toward `WORKER_MAX_WASM_INSTANCES` (and `WORKER_MAX_HTTP_WORLDS` when using outbound HTTP) |

### Release-verified capabilities

When a player connects to `/relay/...`, `/physics/...`, or `/wasm/...`, the runtime verifies
every capability against the publisher's **`gg.devolve.game.catalog` ->
`gg.devolve.game.build` manifest** (rejecting undeclared capabilities with HTTP
`403 capability_not_enabled`), never trusting the untrusted `config` object
inside a player's `gg.devolve.world` record:

1. **Realtime Physics (`/physics/<hostDid>/<rkey>`):** Checks `"services": ["physics"]`
   and reads `allowCustomScenes` and `callers` from the publisher's build. For an
   `AssetPhysicsScene` (like `scenes/courtyard.dphys`), `PdsWasmModuleLoader` looks
   up the expected CID in the build's signed `files` table and fetches the blob
   from the build storage PDS. For a `BlobPhysicsScene(did, cid)`, it checks
   `allowCustomScenes == true` before fetching from `did`'s PDS. Verified `.dphys`
   bytes stay in a shared in-memory LRU cache keyed by `did/cid` across all Worlds
   on the host, then boot directly into `PhysicsWorldModule` in-process.
2. **Custom WebAssembly (`/wasm/<hostDid>/<rkey>`):** Verifies `"services": ["stateless-worker", "stateful-worker"]`
   and the `.wasm` blob CID, enforces `capacity`, `tickHz`, and `callers`, restores
   any private checkpoint from `node authority`, and runs `WasmWorldAuthority` inside
   `WasmHostPool`.
3. **Managed Relay service (`/relay/<hostDid>/<rkey>`):** Attaches `RelayWorldModule` directly
   in Dart with zero Wasmtime spawn and zero authority calls.

## How Realtime Physics runs in-process

### One OS process across all Physics Worlds

A `multiplayer_runtime` server does not spawn a separate OS process, Dart isolate, or Wasm worker per Physics World. All live `physics/<hostDid>/<rkey>` rooms run inside the single `multiplayer_runtime` Dart process.

Each active room allocates one `PhysicsWorldModule` Dart object backed by its own `PhysicsCommon` + `rp3d::PhysicsWorld` instance on the native heap over `dart:ffi`. On every `50 ms` tick (`20 Hz`), `WorldSupervisor` steps each active `PhysicsWorldModule`, which calls straight into its own `rp3d::PhysicsWorld` in-process with zero IPC or cross-process serialization. Each `PhysicsCommon`'s C++ `MemoryManager` pre-reserves about `6 MiB` of native heap (`5 MiB` `HeapAllocator` plus `1 MiB` `SingleFrameAllocator`, or roughly `1.5 GiB` at `256` concurrent Physics Worlds), and `React3dPhysicsBackend` disposes temporary vertex arrays, collision shapes, and meshes immediately when bodies despawn or scenes reload.

Because every room owns its own isolated `PhysicsCommon` and `rp3d::PhysicsWorld` (with no mutable global simulation state shared across C++ worlds), completely different games (a zero-G space arena and a bowling game) and dozens of lobbies of the same game run concurrently inside the same server process with zero cross-world collision, raycast, or gravity bleed, while sharing decoded `.dphys` scene bytes through the `(did, cid)` LRU cache. Note that this isolation is logical and data-level rather than OS-process-fault-isolated: unlike `/wasm/...` rooms sandboxed inside `devolve-wasm-host` child processes, a native C++ fault or OOM inside one Physics World would affect the `multiplayer_runtime` process itself. Every room is created with `destroyOnIdle: true`, so once all players disconnect and the 5-minute idle timer expires, `WorldSupervisor` calls `React3dPhysicsBackend.dispose()` and frees the C++ memory immediately.

### `PhysicsWorldModule` vs. `PhysicsBackend`

Inside `packages/physics_react3d`, live physics is split into two layers:

- **`PhysicsWorldModule`** implements `WorldModule` (just like `RelayWorldModule` and `WasmWorldAuthority`). It manages verified WebSocket slot-to-DID ownership, loads `.dphys` scenes (`applyScene`, setting up Baked Objects from `colliders`, `kinematics`, `heightfield`, and tick-0 `bodies`, plus `prefabs` and `customBodies` rules for Runtime Objects spawned via `spawnPrefab` and `addBody`), steps periodic kinematic motions on the server clock, keeps Baked Objects immutable while enforcing `BodyControl`, `PhysicsPrefab`, and `CustomBodyRules` limits, drives forces with self-propulsion `maxSpeed` caps via `setForce`/`clearForce`, clamps force/impulse vectors, despawns player bodies on leave, and encodes the 20 Hz snapshot JSON.
- **`PhysicsBackend`** is the swappable rigid-body engine adapter (`createWorld`, static and dynamic body methods, `step`, `dynamicBodyPoses`, `drainCollisions`, `dispose`). `React3dPhysicsBackend` drives native C++ `ReactPhysics3D` over FFI in production, `KinematicBackend` provides a pure-Dart fallback for unit tests without native libraries, and future engines (such as `Box3D`) can plug into the same interface without changing `.dphys` decoding, security checks, or the wire protocol.

### Multi-layer physics limits and how they are enforced

To prevent a huge map, abusive client messages, or a flood of Worlds from overloading the single runtime process, limits are enforced at three layers:

1. **`.dphys` download & decode (`PdsWasmModuleLoader` + `PhysicsScene.validate`):** Streaming `getBlob` aborts if a scene exceeds `4 MiB` (`maxSceneBytes`). Clients send `loadScene` after joining an awake room. The runtime replies over the WebSocket with an `invalid_config` acknowledgement if a scene exceeds `256` static colliders, `32` `PhysicsKinematic` bodies, `64` total moving bodies (`kinematics` + `bodies`), `16` `PhysicsPrefab` templates, `65,536` total mesh triangles across `StaticTrimesh`/`StaticConvex`/`ConvexShape` buffers, `64 x 64` heightfield cells (`65 x 65` float samples), `-50..50` m/s² gravity axes, or finite dimension/mass bounds.
2. **In-room simulation & per-DID guardrails (`PhysicsWorldModule`):** `WorldModuleRouter` hardcodes the physics tick rate to `20 Hz` (never overridable by World records or games). Live rooms cap `_staticColliderIds` at `256` and `_kinematicBodies.length + _dynamicBodies.length` at `64`. On `addBody`, `PhysicsWorldModule` counts bodies tagged with `spawnedByDid == peer.did` against `CustomBodyRules.maxPerPlayer`, validates `[minExtent, maxExtent]` and `[minMass, maxMass]`, and rejects overwriting another DID's body ID; on `spawnPrefab`, it enforces the prefab's exact shape, mass, and per-`(did, prefab)` `maxPerPlayer` limit. All force and impulse vectors are magnitude-clamped (`_clampVector`, hard-capped at `100,000.0` N and `10,000.0` N·s, with self-propulsion capped at `maxSpeed` up to `200.0` m/s), inbound commands are rate-limited to `60/sec` per slot, disconnecting peers have held `setForce` cleared, and leaving peers have their spawned bodies removed.
3. **Transport, tenant, and node quotas (`RealtimeServer` & `WorldSupervisor`):** WebSocket connections are capped at `64 KiB` frames, `30 msg/s` for Relay and Wasm, `120 msg/s` for Physics, and `8 KiB/s` inbound per socket plus `512 KiB/s` outbound fan-out per World. `RealtimeServer` enforces concurrent Worlds per Game, concurrent Worlds per DID (counting `/physics/...` and `/relay/...` on the same `<hostDid>/<rkey>` as one World), daily per-Game egress, and moderation revocations (`destroyWorldsForGame` / `destroyWorldsForDid`). `WorldSupervisor` enforces node-wide `REALTIME_MAX_SESSIONS` (`256` default) and `REALTIME_MAX_CAPACITY` (`4,096` slots default) ceilings.

## Operating and scaling the runtime

Because `RelayWorldModule` runs in-process without `devolve-wasm-host` or
`node authority`, operators have two deployment options:

- **Combined runtime (default for self-hosting):** Run `apps/multiplayer_runtime`
  with `devolve-wasm-host` and `WORKER_AUTHORITY_URL` configured. One service
  handles zero-Wasm relay/physics games and sandboxed Wasm games, reserving
  `WORKER_MAX_WASM_INSTANCES` strictly for Worlds that actually execute custom
  Wasm code.
- **Dedicated relay tier:** Run `RealtimeServer` wired only to
  `RelayWorldModule` on lightweight hosts without Linux `seccomp`, Wasmtime
  children or `node authority` access, while routing Wasm-backed games to
  hardened Multiplayer Runtime hosts.

## Writing a custom Dart server

Most game developers never implement `WorldModule` directly: browser games use
`WorldConnection` with the managed Relay service, managed referees compile to WebAssembly,
and studios with existing backends run their own WebSocket servers in any
language.

If you are building a publisher-hosted or player-hosted server **in Dart**, you
can implement `WorldModule` directly and host it with `WorldServer` (for local
development and fixed endpoints) or `RealtimeServer` (to resolve published
`gg.devolve.world` records and verify play tickets).

## Agent relay (`AgentRelay`)

`apps/multiplayer_runtime` mounts a stateless, RAM-only `AgentRelay` on port `8081` alongside `RealtimeServer` (`/agent/backhaul/<id>` and `/agent/mcp/<id>`) for [Design Mode MCP pairings](/docs/player-agents/#how-it-works).

Although it runs in the same process and port, `AgentRelay` is a separate handler rather than a `RelayWorldModule` channel because the two protocols have different shapes and trust models:

- **HTTP JSON-RPC ↔ WebSocket correlation:** Local harnesses (Codex, Antigravity, DeepSeek Harness) send Streamable HTTP MCP `POST` requests rather than Devolve's binary WebSocket relay frames. `AgentRelay` holds each HTTP request open, forwards a `{type: "call", id}` frame down the tab's WebSocket, and matches the returning `{type: "reply", id}` back to that HTTP response within a 30-second timeout.
- **Larger payloads:** `RelayWorldModule` caps game packets at `1,023` bytes for low-latency fan-out, while Design Mode transfers `.glb` meshes and `<canvas>` PNG screenshots up to `4 MiB` per call.
- **No World or Play Ticket:** Design Mode works in single-player games with no `gg.devolve.world` record, and a local CLI harness has no AT Protocol DID or Play Ticket. Instead, pairings use throwaway ephemeral tokens (`tabKey` and `bearer`, hashed to `id = sha256(bearer)`) that expire as soon as the tab closes.

When a browser tab connects to `/agent/backhaul/<id>`, it sends a `register` JSON frame with its server name, `instructions`, and tool schemas so `AgentRelay` can answer MCP `initialize` and `tools/list` directly from RAM and validate tool names before forwarding `tools/call`. Because pairings don't require an account, `AgentRelay` enforces strict per-pairing memory and rate limits:

| Limit | Default | Environment variable |
| --- | --- | --- |
| Session lease | `30 min` (renewable up to `4 h`) | - |
| `register` frame / `instructions` | `64 KiB` frame, `4,096` chars instructions | - |
| Tools per tab | `32` tools (`2,048` chars description each) | - |
| Max request / image size | `4 MiB` | `AGENT_RELAY_MAX_REQUEST_BYTES` |
| Max active pairings (global / per IP) | `256` / `4` | `AGENT_RELAY_MAX_PAIRINGS` / `AGENT_RELAY_MAX_PAIRINGS_PER_IP` |
| Concurrent tool calls per tab | `8` (`30 s` timeout each) | - |
