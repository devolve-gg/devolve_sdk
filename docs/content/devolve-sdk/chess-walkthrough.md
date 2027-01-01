---
title: Chess walkthrough
description: Follow a player-created World from publishing and player-owned chess sets to invite links, a Wasm referee and saved moves.
---

In a game like chess, players expect to set up a table, send a friend a link and start playing. Nobody wants to wait for the developer to provision a server. They also expect the rules to be enforced fairly, and the game to still be there when they come back next week.

This walkthrough follows one game of chess from end to end. A developer publishes the game, Alice designs her own piece set, creates a table, and plays Bob. Each step links to the page that covers it in depth.

Chess is a good example of the **player-created World** model: the developer ships the game and the rules, and players create the Worlds. If you'd rather the developer own and operate every World, read the [MMORPG walkthrough](/docs/mmorpg-walkthrough/) afterwards.

## Publishing the game

The developer bundles the browser client, the default pieces and a compiled referee, `chess_referee.wasm`, together in `./dist`.

The [release manifest](/docs/game-publishing/#add-a-referee-or-physics-to-your-game) does two things:

- It declares `chess_referee.wasm` as an event-driven referee (`tickHz: 0`). The referee only runs when a player sends a move, so there is no simulation loop to pay for.
- It lists `com.example.chess.pieceSet` under `playerCollections`, so players are allowed to save their own custom pieces.

Before going live, the developer runs `devolve preview ./dist` and plays a test match with the default pieces. Then `devolve publish DRAFT_ID --yes` makes the listing live using the ID printed by the preview command.

## Signing in

Alice opens the play link. The Game CDN loads the published build and verifies each file against its content identifier (CID), so she always runs exactly what the developer published.

Alice can [start as a guest](/docs/accounts/#start-as-a-guest). In this example she signs in with her existing AT Protocol handle, so her custom pieces live in her permanent account from the start:

#### Dart

```dart
final devolve = Devolve(game: chessCatalogUri);
final alice = await devolve.signIn(handle: 'alice.example.com');
```

#### TypeScript

```ts
const devolve = new Devolve({ game: chessCatalogUri });
const alice = await devolve.signIn({ handle: 'alice.example.com' });
```

## Designing a custom piece set

Alice wants a marble chess set. Her pieces belong to her, not to the developer, so they're stored in her own AT Protocol repository rather than in the game's release.

### Authoring in Design Mode

Alice opens the Devolve overlay and enters Design Mode ([Player Agents & Harnesses](/docs/player-agents/)). The game switches to its piece-turntable stage, and Alice pairs her local coding agent.

She asks the agent for a taller knight. The agent calls the game's `set_piece_mesh` tool, then uses the built-in `capture_viewport` tool to look at the live turntable. Alice sees that the new knight hides the pawn behind it, and asks for a shorter crest.

### Saving the set

When Alice clicks **Save**, the game uploads her meshes and textures with `alice.uploadBlob`. It then writes a [piece-set record](/docs/player-content/#upload-files-and-save-a-record) to her repository at `at://did:plc:alice/com.example.chess.pieceSet/marble`.

### Showing it to other players

When Alice joins a match, her client announces that she's using her `marble` piece set. Bob's client [loads and verifies the files](/docs/player-content/#load-another-players-creations) from `PublicRepository('did:plc:alice')`. He sees Alice's marble pieces for White, and his own wooden pieces for Black.

Bob's client doesn't blindly trust what Alice uploaded. If a file is missing, invalid or larger than the `maxBytes` limit, his client falls back to the default mesh.

## Creating a table

Alice clicks **New Public Table**. Her client creates a World:

```ts
alice.createWorld({ label: 'Friday Blitz', capacity: 8, listed: true })
```

This writes a [World record](/docs/creating-worlds/#whats-in-a-world-definition) to **Alice's own repository**, at `at://did:plc:alice/gg.devolve.world/3l8k2m9x7q22a`:

```json
{
  "$type": "gg.devolve.world",
  "game": "at://did:plc:dev/gg.devolve.game.catalog/3k9...",
  "label": "Friday Blitz",
  "hosting": "managed",
  "endpoint": "wss://realtime.devolve.gg/play/did:plc:alice/3l8k2m9x7q22a",
  "capacity": 8,
  "listed": true,
  "status": "active",
  "createdAt": "2026-12-08T16:00:00Z"
}
```

Because `listed` is `true`, AppView indexes the table and Bob can find it with `devolve.discoverWorlds()`. Alice can also skip the directory and send Bob a link directly using `world.createPlayLink()`.

Notice what the record doesn't contain: a choice of referee. Alice can't swap in a `.wasm` file that lets White move twice. The managed runtime always loads `chess_referee.wasm` from the developer's verified release.

## Playing a match

Alice and Bob both connect to the World. Behind the scenes, the SDK exchanges each player's session for a single-use [play ticket](/docs/identity/#who-holds-each-credential) and opens a channel to the World's sandboxed `chess_referee.wasm` instance ([Custom WebAssembly](/docs/custom-wasm/)).

Alice listens for board updates, then sends her first move:

#### Dart

```dart
final channel = await alice.connectWasm(world);

channel.messages.listen((bytes) {
  displayBoard(jsonDecode(utf8.decode(bytes)));
});

channel.sendBytes(Uint8List.fromList(utf8.encode(jsonEncode({'move': 'e2e4'}))));
```

#### TypeScript

```ts
const channel = await alice.connectWasm(world);
const decoder = new TextDecoder();

channel.onBytes((bytes) => {
  displayBoard(JSON.parse(decoder.decode(bytes)));
});

channel.sendBytes(new TextEncoder().encode(JSON.stringify({ move: 'e2e4' })));
```

The client only *asks* to move. The referee decides whether the move happens: it checks that Alice owns the White seat, that it's White's turn and that `e2e4` is legal. If so, it broadcasts the new position to both players and any spectators.

## Checkmate, or coming back later

After every accepted move, `chess_referee.wasm` emits a checkpoint containing the board, the move history, the clocks and the assigned player DIDs.

If everyone closes their laptops and comes back days later, the runtime [restores the private checkpoint](/docs/updating-world-state/#coming-back-three-weeks-later) from the authority database, through `on_restore`, before admitting the first player back in.

<a id="7-worker-abi-and-isolation"></a>
When the game ends in checkmate, the referee [requests a match result record](/docs/worker-abi/#3-unified-atproto-authority-records). The authority service writes it under the Game Authority's DID, so neither player can edit the result.

Alice's marble set stays in her own account, ready for her next match. Any other game that understands `com.example.chess.pieceSet` can use it too.
