---
title: World State
description: How to save game progress across world.config, player accounts, and WebAssembly checkpoints instead of keeping everything in memory.
---

<a id="where-state-lives"></a>
Saving World state is completely optional. If you're making a drop-in match where scores reset once everyone leaves, you don't need to save anything at all. Just keep player positions, projectiles, and scores in memory over [Relay](/docs/relay/), [Physics](/docs/realtime-physics/), or [Custom WebAssembly](/docs/custom-wasm/).

When you want progress to survive after everyone closes their browser, you save it. That way players can reconnect, spectate, or come back days later.

Devolve doesn't lock you into a fixed database schema. Instead, you pick one of three places to save state depending on *who* needs to write it:

- **`world.config`:** when only the World owner writes match setup or slow-changing state.
- **Each player's account:** when multiple players need to write their own turns or actions.
- **A [Custom WebAssembly](/docs/custom-wasm/) worker:** when a server needs to save hidden state or write official records that players can't forge.

<a id="bootstrapping-world-state"></a>
<a id="save-progress-between-visits"></a>
## 1. Save owner-managed state in `world.config`

Every World record has an open `config` field that holds any JSON you like. Pass `config` to `user.createWorld(...)` to create the World and its starting state in one step. For official studio Worlds, pass `--config` to `devolve world create` instead.

Every player who joins or loads the World gets `world.config` right away.

When the owner wants to update it later, call `user.updateWorld(...)`. The SDK checks the record's version before writing so two open tabs won't overwrite each other, and it leaves your invite and access settings untouched:

### Dart

```dart
// Create the World and its initial setup in one call:
final world = await user.createWorld(
  label: 'Friday Chess',
  capacity: 2,
  config: {
    'white': user.did,
    'fen': 'startpos',
  },
);

// Later, the World owner saves a new board position or next map:
if (user.did == world.ownerDid) {
  await user.updateWorld(
    world,
    config: {
      'white': world.ownerDid,
      'black': bobDid,
      'fen': nextFen,
    },
  );
}

// Any player or spectator reads it straight off the World:
final currentConfig = world.config as Map<String, dynamic>?;
```

### TypeScript

```ts
// Create the World and its initial setup in one call:
const world = await user.createWorld({
  label: 'Friday Chess',
  capacity: 2,
  config: {
    white: user.did,
    fen: 'startpos',
  },
});

// Later, the World owner saves a new board position or next map:
if (user.did === world.ownerDid) {
  await user.updateWorld(world, {
    config: {
      white: world.ownerDid,
      black: bobDid,
      fen: nextFen,
    },
  });
}

// Any player or spectator reads it straight off the World:
const currentConfig = world.config as Record<string, unknown> | null;
```

Keep two things in mind: only `world.ownerDid` can edit `world.config`, and everything stored on AT Protocol is public.

## 2. Let each player write to their own account

In AT Protocol, Bob can't edit a World record owned by Alice. If you're building a turn-based game where either player needs to save a move while the other is offline, store each player's moves in their own account instead. Because each player only writes to their own repository, neither one can overwrite the other's history.

First, define a custom collection for your game and add it to `playerCollections` in `devolve.json`. See [Player content](/docs/player-content/) for how collections work.

Have Alice store the player list in `world.config`, like `{'white': aliceDid, 'black': bobDid}`. Then let each player save their own moves using `world.recordKey`, which is a fixed key tied to that World:

### Dart

```dart
await user.updateRecord(
  'com.example.chess.moves',
  world.recordKey,
  (current) => {
    'world': world.uri,
    'moves': [...((current?['moves'] as List?) ?? const []), 'e2e4'],
  },
);

// Read and verify both players' move lists:
final whiteMoves = await devolve
    .publicRepo(whiteDid)
    .collection('com.example.chess.moves')
    .load(world.recordKey);
final blackMoves = await devolve
    .publicRepo(blackDid)
    .collection('com.example.chess.moves')
    .load(world.recordKey);
```

### TypeScript

```ts
await user.updateRecord('com.example.chess.moves', world.recordKey, (current) => {
  const previous = current?.moves;
  const moves = Array.isArray(previous)
    ? previous.filter((move): move is string => typeof move === 'string')
    : [];
  return { world: world.uri, moves: [...moves, 'e2e4'] };
});

// Read and verify both players' move lists:
const [whiteMoves, blackMoves] = await Promise.all([
  devolve.publicRepo(whiteDid).collection('com.example.chess.moves').load(world.recordKey),
  devolve.publicRepo(blackDid).collection('com.example.chess.moves').load(world.recordKey),
]);
```

If players aren't connected over a live [Relay](/docs/relay/), call `.watch(world.recordKey, ...)` on that collection to poll for new moves.

<a id="coming-back-three-weeks-later"></a>
## 3. Save checkpoints and records from WebAssembly

If your game runs a [Custom WebAssembly](/docs/custom-wasm/) worker, you have two ways to save state from the server.

**Private checkpoints (`FLAG_CHECKPOINT_BYTES` / `on_restore`)** let your worker save binary state when a World goes idle, then restore it when players come back. Devolve stores these checkpoints in a private authority database instead of the public AT Protocol feed. That means you can safely save hidden state like a shuffled deck of cards or fog of war. If an existing checkpoint can't be loaded when a player rejoins, the runtime rejects the join rather than starting empty and wiping saved progress.

**Public authority records (`FLAG_WRITE_RECORDS`)** let your worker publish official match results, leaderboards, or character records to AT Protocol. Devolve writes these under your game's [Game Authority](/docs/worlds/#game-authority) account (`game.authorityDid`), so players can read them without being able to fake them. Read the DID with `await devolve.game.authorityDid` in Dart or TypeScript. The lookup returns `null` until AppView can find a provisioned authority.

<a id="how-often-to-persist"></a>
## How often should you save?

AT Protocol is built for durable saves, not 20 to 60 Hz game ticks. Never write records inside a render loop or on every movement update:

- **Turn-based games:** save once per turn, like right after a chess move.
- **Round-based or lobby games:** save at clear milestones, like when seats lock in, a map rotates, or a match finishes.
- **Continuous worlds (like an MMORPG):** keep movement and combat in memory. Save periodically or when durable progress changes, like loot, quests, or logouts. On Devolve's managed platform, [Custom WebAssembly](/docs/custom-wasm/) workers save checkpoints at most once every 5 seconds. See [limits & quotas](/docs/limits/) for full details.
