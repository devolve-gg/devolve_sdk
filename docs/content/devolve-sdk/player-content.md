---
title: Player content
description: Save custom items, 3D assets, and public progress to a player's own account, and load creations from other players.
---

Every player on Devolve has their own AT Protocol account. You can save data directly to that account for things that belong to the player rather than to a single match.

Good examples are custom 3D avatars, chess piece sets, player-made levels, or solo progress. Because the data lives in the player's own account, it follows them across Worlds. Other games can even read it if they understand the same format.

If you just want to store match settings or progress for one specific World, use [`world.config`](/docs/updating-world-state/) instead.

## Define a schema for your item

AT Protocol groups player data into **collections**. Each collection uses a reverse-domain name that you control, like `com.example.chess.pieceSet`.

You describe the shape of records in that collection with a JSON schema called a **lexicon**:

```json
{
  "lexicon": 1,
  "id": "com.example.chess.pieceSet",
  "defs": {
    "main": {
      "type": "record",
      "key": "any",
      "record": {
        "type": "object",
        "required": ["name", "knightModel"],
        "properties": {
          "name": { "type": "string", "maxLength": 80 },
          "knightModel": { "type": "blob", "accept": ["model/gltf-binary"] }
        }
      }
    }
  }
}
```

Before your game can write to a collection, list it under `playerCollections` in `devolve.json`. When a player signs in with OAuth, Devolve uses this list to ask them for write permission to those collections:

```json
{
  "format": 1,
  "name": "My Chess Game",
  "playerCollections": ["com.example.chess.pieceSet"]
}
```

Publish the updated build before using a new collection. The Game CDN and AppView OAuth fallback take the collection list from the published release and also request permission for `gg.devolve.world`. Players can sign in again to grant newly added permissions. If you serve your own public OAuth client metadata, include the same collection permissions there. [External web hosting](/docs/accounts/#external-web-hosting)

## Upload files and save a record

AT Protocol stores records as small JSON objects. If your item includes binary files like 3D models or textures, upload those files first with `user.uploadBlob`. The SDK checks the file size, MIME type, and SHA-256 hash returned by the player's server, and gives you back a blob reference.

Next, call `user.setRecord` to save the JSON record with that blob reference inside it. The same calls work for both guest and OAuth accounts:

### Dart

```dart
final model = await user.uploadBlob(
  knightGlbBytes,
  mimeType: 'model/gltf-binary',
);

await user.setRecord('com.example.chess.pieceSet', 'marble', {
  'name': 'Carrara Marble',
  'knightModel': model.toJson(),
});
```

### TypeScript

```ts
const model = await user.uploadBlob(knightGlbBytes, 'model/gltf-binary');

await user.setRecord('com.example.chess.pieceSet', 'marble', {
  name: 'Carrara Marble',
  knightModel: model,
});
```

### Updating and deleting records

`user.setRecord` overwrites the record at that key. If you need to read the current value and change part of it, like incrementing a counter, use `user.updateRecord` instead. Under the hood it checks the record's version before writing, so two open browser tabs won't overwrite each other's changes.

#### Dart

```dart
await user.updateRecord(
  'com.example.chess.progress',
  'main',
  (current) => {
    'completedPuzzles': ((current?['completedPuzzles'] as int?) ?? 0) + 1,
  },
);
```

#### TypeScript

```ts
await user.updateRecord('com.example.chess.progress', 'main', (current) => {
  const completed = current?.completedPuzzles;
  return { completedPuzzles: (typeof completed === 'number' ? completed : 0) + 1 };
});
```

To remove a record completely, call `await user.deleteRecord(collection, key)`.

## Load another player's creations

All records in a player's repository are public. Any client can read records and download blobs from another player's account using their DID, with no sign-in required.

Always pass `maxBytes` when calling `readBlob` so a malicious player can't make other clients download a huge file. The SDK also verifies each blob's hash against the record before returning the bytes:

### Dart

```dart
final repo = PublicRepository(opponentDid);
final record = await repo.collection('com.example.chess.pieceSet').load('marble');

if (record != null) {
  final glbBytes = await repo.readBlob(
    parseBlob(record.value['knightModel']),
    maxBytes: 10 * 1024 * 1024,
  );
  renderCustomKnight(glbBytes);
}
```

### TypeScript

```ts
import { Devolve, parseBlob } from 'devolve-sdk';

const repo = Devolve.publicRepo(opponentDid);
const record = await repo.collection('com.example.chess.pieceSet').load('marble');

if (record) {
  const glbBytes = await repo.readBlob(parseBlob(record.value.knightModel), 10 * 1024 * 1024);
  renderCustomKnight(glbBytes);
}
```

Call `repo.collection(...).watch('marble')` for a Dart stream or a TypeScript `ReadableStream`. TypeScript also accepts `watch('marble', onChange)` and returns an unsubscribe function. Cancel the stream or call the unsubscribe function when the player leaves the screen.

If players also author custom animations for their items or characters, see [Animations](/docs/animations/#save-and-load-player-animations) for `PublicAnimationStore` and `AnimationSlot`, which layer optimistic CID checks and baseline fallback on top of these same public player records.
