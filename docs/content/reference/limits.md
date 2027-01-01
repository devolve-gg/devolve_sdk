---
title: Managed limits & quotas
description: Enabling managed realtime on devolve.gg, Free Tier quotas, per-socket rate limits, WebAssembly budgets, and release size limits.
---

To keep the managed `devolve.gg` platform fast and resistant to abuse, managed realtime hosting is **opt-in per game** and enforces rate and bandwidth limits.

Publishing a `gg.devolve.world` record to an account costs nothing while empty. Only **live Worlds** with at least one connected player count toward your active World quotas.

## Enabling managed realtime

1. Publish your game and sign in to the **[devolve.gg publisher portal](https://devolve.gg/publish/)** with your publisher AT Protocol account.
2. Open your game and select **Connect to the Devolve API** if prompted. Your account provider authorizes writes to your repository. Devolve separately verifies that you own the game before showing analytics or letting you change hosting settings.
3. Toggle **Enable Managed Realtime** for this game, or run `devolve realtime enable GAME_ID`. The free tier covers up to three enabled games per publisher DID. Disable one game to free a slot for another.

Managed Worlds require an enabled grant for that game's catalog URI, otherwise joins return HTTP `403` (`realtime_not_enabled`). Every WebSocket connection also requires an AppView-signed, single-use Play Ticket (`pt_…`) and is limited to `60` connection attempts per minute per client IP (or `/64` IPv6 prefix).

## Managed realtime quotas (Free Tier)

| Quota | Limit |
| --- | --- |
| **Enabled free-tier Games per publisher DID** | `3` |
| **Concurrent live Worlds per Game** | `4` |
| **Connected slots per World (`capacity`)** | `1..16` |
| **Concurrent live Worlds per player DID** | `3` (official Worlds owned by `publisherDid` count against the Game quota instead) |
| **Inbound rate per socket** | `30 messages/sec` for Relay and Wasm, `120 messages/sec` for Physics, and `8 KiB/sec` |
| **Outbound World fan-out** | `≤ 512 KiB/sec` |
| **Daily Game egress budget** | `1 GiB / day` (resets 00:00 UTC) |

Exceeding concurrent World or daily egress caps returns HTTP `429` (`quota_exceeded` or `daily_quota_exceeded`). If your game needs higher concurrency or custom networking, you can point Worlds at your own WebSocket server at any time.

## Realtime transport & lifecycle

| Limit | Value |
| --- | --- |
| **Disconnect grace window** | `15 seconds` (holds the player's slot across brief Wi-Fi drops) |
| **Idle World sleep** | `5 minutes` after the last player disconnects |
| **Max raw WebSocket frame** | `64 KiB` |
| **Managed Relay service `broadcast` / `sendTo` payload** | `≤ 1,023 bytes` (stateless, with no server-stored player state) |

## Realtime Physics (`ReactPhysics3D`)

See **[Realtime Physics](/docs/realtime-physics/)** for loading `.dphys` scenes with `physics.loadScene`:

| Limit | Value |
| --- | --- |
| **Server tick & snapshot rate** | Fixed `20 Hz` (one step and snapshot every `50 ms`) |
| **Binary `.dphys` scene file** | `≤ 4 MiB`, up to `65,536` mesh triangles across `trimesh` and `convex` shapes |
| **Baked static & trigger colliders** | Up to `256` boxes, spheres, capsules, convex hulls, or triangle meshes per World, plus optional `65 × 65` heightfield |
| **Dynamic bodies, kinematics & prefabs** | Up to `64` active moving bodies per World (up to `32` `PhysicsKinematic` Baked Objects plus `bodies` and Runtime Objects), `16` named `PhysicsPrefab` templates, and per-DID `CustomBodyRules` (`maxPerPlayer`) caps |
| **Control input rate** | Up to `60` `setForce`/`clearForce`/impulse/spawn frames/sec per slot (within the socket rate cap) |

## Bundled WebAssembly modules & persistence

See **[Wasm worker ABI](/docs/worker-abi/)** for binary layout and host flags:

| Limit | Value |
| --- | --- |
| **Module binary size** | `≤ 512 KiB` (`wasm32-unknown-unknown`, zero imports) |
| **Linear memory & CPU fuel** | `≤ 8 MiB` (`128` pages), `1,000,000` Wasmtime fuel per step (`≤ 16 KiB` packed event batch/step) |
| **Simulation tick rate (`tickHz`)** | `0` (event-driven) or `1..60 Hz` |
| **Private Wasm checkpoints (`on_restore`)** | `≤ 64 KiB` in `authority.db`, persisted at most once every `5 seconds` |
| **Custom authority records (`FLAG_WRITE_RECORDS`)** | `≤ 16 KiB` each, up to `8`/step, `30`/hour per World, `200`/hour per Game |
| **Approved outbound HTTPS (`FLAG_HTTP_REQUEST`)** | Max `2` in-flight calls/World, `8 KiB` request/response, `5 s` timeout, `60`/min per World and per Game, default `1,000`/day per secret |

## Design Mode (`AgentRelay`) & Game Builds

- **Design Mode MCP relay ([Player agents & harnesses](/docs/player-agents/)):** Up to `4` active pairings per IP, `4 MiB` max JSON-RPC payload, `30 s` tool-call timeout, and `30 min` idle expiry.
- **Game Builds ([Publisher CLI & devolve.json](/docs/publisher-cli/#release-storage--verification)):** Up to `256` files per build, `256 MiB` per single file, `512 MiB` total build size, `256 KiB` listing icon, and up to `8` gallery screenshots (`≤ 1 MiB` each).
