---
title: Multiplayer
description: Connect a World to Devolve's managed Relay service, 20 Hz ReactPhysics3D physics service, or a custom WebAssembly worker runtime.
---

Storing [World State](/docs/updating-world-state/) directly in an AT Protocol account is completely fine for a slow-moving, turn-based game like correspondence chess.

However, there are real-world limits for how often (and how much) you can write to an AT Protocol account. For a multiplayer game where everything happens *live*, fast-moving state needs to stay in memory over a live connection.

The managed [devolve.gg](https://devolve.gg) platform runs three services you can connect to any [World](/docs/creating-worlds/):

1. **[Relay](/docs/relay/)** (`user.connectRelay(world)`): re-broadcasts live messages to everyone connected to a World and stamps each packet with the sender's verified DID.
2. **[Realtime Physics](/docs/realtime-physics/)** (`user.connectPhysics(world)`): steps a 20 Hz server-side `ReactPhysics3D` simulation for Baked Objects (map colliders, triggers, and props) and Runtime Objects (player characters and projectiles).
3. **[Custom WebAssembly](/docs/custom-wasm/)** (`user.connectWasm(world)`): runs a custom `.wasm` referee or simulation module bundled inside your Game Build, with private sleep/wake checkpoints and a dedicated [Game Authority](/docs/worlds/#game-authority) account.

## Mix and match on the same World

You don't have to pick a single mode for your entire game. Every service connects to the same `World` object, and opening more than one service on the same World (for example, `connectPhysics(world)` for 20 Hz 3D movement alongside `connectRelay(world)` for chat and round events) counts as a **single active World** toward your [Managed Realtime quotas](/docs/limits/).

To use managed multiplayer on `devolve.gg`, publish your game and toggle **Enable Managed Realtime** in the [publisher portal](https://devolve.gg/publish/) (or run `devolve realtime enable GAME_ID` in the CLI). You're never locked in: a World can also point its `endpoint` at your own WebSocket server in any language.

## Pick a service

- **[Relay](/docs/relay/)** when clients can run the game rules locally and just need authenticated live messaging.
- **[Realtime Physics](/docs/realtime-physics/)** when you want server-enforced 3D movement, gravity, colliders, and triggers without writing server code.
- **[Custom WebAssembly](/docs/custom-wasm/)** (and **[Wasm worker ABI](/docs/worker-abi/)**) when you need an authoritative referee, hidden state, or custom server rules.
