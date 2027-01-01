---
title: MMORPG walkthrough
description: Publish an online RPG with studio-owned regional shards, instant guest accounts, an authoritative 20 Hz simulation, and player-owned cosmetics.
---

In an MMORPG or a shared town hub, the developer usually wants the opposite of chess. Players shouldn't create their own servers. The studio wants a small set of **official regional shards** that it owns, with loot, combat and progression that no player can tamper with. Players still want to personalise their characters, and keep what they make.

This walkthrough follows a fictional game, *Starfall Online*, from publishing through to a busy launch weekend. Each step links to the page that covers it in depth.

In the [Chess walkthrough](/docs/chess-walkthrough/), players create their own tables and share invite links. Here, only the studio creates Worlds.

## Publishing the game

The studio (`did:plc:studio111…`) bundles its browser client, its 3D world assets and a WebAssembly zone simulation, `zone_sim.wasm`, together in `./dist`.

The release manifest does three things:

- It points the `worker` at `zone_sim.wasm`, which ticks at `20 Hz` for up to 64 players per room.
- It allows both `player` and `guest` callers into the room, so new players don't need an account.
- It declares `com.example.starfall.cloak` under `playerCollections`, so players can save cosmetics they craft.

```json
{
  "format": 1,
  "name": "Starfall Online",
  "entry": "index.html",
  "playerCollections": ["com.example.starfall.cloak"],
  "worker": {
    "module": "zone_sim.wasm",
    "abi": 1,
    "operations": {},
    "world": { "callers": ["player", "guest"], "tickHz": 20, "capacity": 64 }
  }
}
```

The studio runs `devolve preview ./dist`, then `devolve publish DRAFT_ID --yes` with the draft ID from the preview. That creates the live listing at `at://did:plc:studio111.../gg.devolve.game.catalog/3k2game000001`.

## Creating the official shards

The studio needs a few permanent Worlds, but it doesn't want to build a hidden admin button into the browser client. Instead, it uses the [Publisher CLI](/docs/publisher-cli/#manage-official-worlds) (or the publisher portal) to create two Worlds under **its own publisher repository**:

```sh
devolve world create --game 3k2game000001 --label "US-East 1" --capacity 64 --listed
# -> at://did:plc:studio111.../gg.devolve.world/3k2useast0001

devolve world create --game 3k2game000001 --label "EU-West 1" --capacity 64 --listed
# -> at://did:plc:studio111.../gg.devolve.world/3k2euwest0001
```

`gg.devolve.world` records are separate from the game's build records. Shipping a client bugfix or a new release later never resets or overwrites a live shard.

## Joining as a guest

When Sam clicks **Play** in the directory, *Starfall Online* creates an [invisible guest account](/docs/accounts/#start-as-a-guest) for him straight away. There's no sign-up wall.

Next, Sam needs to pick a shard. Anyone on AT Protocol *could* publish a `gg.devolve.world` record in their own repository that points at `3k2game000001`. The studio doesn't want those showing up as official servers, so the client does two things:

- It ignores `?world=` invite URLs.
- It filters `discoverWorlds` to `devolve.publisherDid`, which the SDK derives automatically from `gameUri`.

#### Dart

```dart
final devolve = Devolve(
  game: 'at://did:plc:studio111.../gg.devolve.game.catalog/3k2game000001',
);
final sam = await devolve.signInAsGuest();

// Only lists Worlds published in did:plc:studio111...'s repository:
final officialShards = await devolve.discoverWorlds(
  ownerDid: devolve.publisherDid,
);
final chosenShard = await showShardSelectScreen(officialShards);
final channel = await sam.connectWasm(chosenShard);
```

#### TypeScript

```ts
const devolve = new Devolve({
  game: 'at://did:plc:studio111.../gg.devolve.game.catalog/3k2game000001',
});
final sam = await devolve.signInAsGuest();

// Only lists Worlds published in did:plc:studio111...'s repository:
const officialShards = await devolve.discoverWorlds({
  ownerDid: devolve.publisherDid,
});
const chosenShard = await showShardSelectScreen(officialShards);
const channel = await sam.connectWasm(chosenShard);
```

> If your game has a single shared town and no shard picker, skip discovery and load the World directly: `await devolve.getWorld('at://did:plc:studio111.../gg.devolve.world/3k2useast0001')`.

## Splitting data by trust

Sam picks `"EU-West 1"`. Inside the shard, *Starfall Online* keeps two kinds of data, and each is stored by whoever should be trusted with it.

**Gameplay state belongs to the game (`await devolve.game.authorityDid`).** Movement, combat, XP and loot drops all run inside `zone_sim.wasm` ([Custom WebAssembly](/docs/custom-wasm/)). Checkpoints and character progression are written under the Game Authority's repository. No browser client can edit its own gold or stats, because no browser client can write there.

**Cosmetics belong to the player (their own DID).** In town, Sam enters [Design Mode](/docs/player-agents/) to paint a custom cloak banner, and saves it as a `com.example.starfall.cloak` record in his guest repository ([Player content](/docs/player-content/)). Nearby players fetch and verify Sam's cloak mesh from `PublicRepository(sam.did)`.

The two never conflict. Sam's cloak is purely visual, and `zone_sim.wasm` still decides hitboxes and stats.

## Scaling up

On launch weekend, `"EU-West 1"` fills up. The studio doesn't redeploy anything. It creates a third shard, and later pauses `"US-East 1"` for maintenance:

```sh
devolve world create --game 3k2game000001 --label "EU-West 2" --capacity 64 --listed
devolve world pause 3k2useast0001
```

Players who refresh the shard screen see `"EU-West 2"` straight away, because the client reads the studio's Worlds each time.

## Keeping the account

Later that evening, Sam decides he wants to keep his character and his cloak for good. The game links his guest account to his AT Protocol handle:

```ts
await sam.linkAccount({
  handle: 'sam.bsky.social',
  migrateCollections: ['com.example.starfall.cloak'],
});
```

His cosmetics move cleanly over to his permanent identity.
