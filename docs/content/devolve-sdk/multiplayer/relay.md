---
title: Relay
description: Send authenticated live messages between players over Devolve's stateless managed Relay service without writing server code.
---

Devolve's **managed Relay service** is a stateless message router for multiplayer Worlds. It doesn't know your game's rules and it doesn't store any game state on the server.

It only does two things:

1. Tracks which players are currently in the room. Every client sees the same `participants` list, ordered by join time, and gets `onJoin` and `onLeave` events.
2. Forwards live messages between players and stamps every packet with the sender's verified DID, so nobody can pretend to be someone else.

Devolve handles room access checks, player verification, and short disconnect recovery for you. Lobbies, teams, spectator roles, and game rules stay in your Game Client.

## Enabling the Relay service

Before your game can use the managed Relay service, enable Managed Realtime for your game in the [publisher portal](https://devolve.gg/publish/) or with the CLI (`devolve realtime enable GAME_ID`).

You don't need any extra `devolve.json` config for Relay. Once Managed Realtime is enabled, Worlds wake up automatically when the first player joins and go back to sleep after everyone leaves, subject to our [Free Tier limits](/docs/limits/).

<a id="stock-relay"></a>
## Connecting to a World

Call `user.connectRelay(world)` to open a `WorldConnection` to the Relay service. If the player arrived from a play link, call `devolve.resolveWorldLink(url)` first to load the `world` object.

Once connected, you have two ways to send messages:

- `broadcast(message)` sends a packet to everyone else in the room.
- `sendTo(targetDid, message)` sends a direct message to one specific player. On the receiving end, `event.isDirect` will be `true`.

Messages are encoded as JSON by default and can be up to `1,023` bytes per packet. In Dart, the type parameter `<T>` sets the expected message type (or you can pass a custom binary `WorldMessageCodec<T>`):

### Dart

```dart
final connection = await user.connectRelay<Map<String, dynamic>>(world);

final messagesSub = connection.onMessage.listen((event) {
  handlePacket(
    senderDid: event.senderDid,
    payload: event.message,
    isDirect: event.isDirect,
  );
});

final joinSub = connection.onJoin.listen((did) => print('$did joined'));
final leaveSub = connection.onLeave.listen((did) => print('$did left'));

await connection.broadcast({'move': 'e2e4'});
```

### TypeScript

```ts
const connection = await user.connectRelay(world);

const stopMessages = connection.onMessage((event) => {
  handlePacket(event.senderDid, event.message, event.isDirect);
});

const stopJoin = connection.onJoin((did) => console.log(`${did} joined`));
const stopLeave = connection.onLeave((did) => console.log(`${did} left`));

await connection.broadcast({ move: 'e2e4' });
```

When a player leaves on purpose, call `await connection.leave()` so their slot frees up immediately. If their Wi-Fi drops unexpectedly, the Relay holds their slot and their place in `participants` for 15 seconds while the SDK reconnects and re-verifies their DID.

## Catching up late joiners

Because the Relay doesn't store game state, a player joining mid-match won't automatically know the current round, scores, or active map.

A simple way to handle this is to have the new player broadcast a state request as soon as they connect, then have **one** existing player reply directly with `sendTo`.

To pick that responder, use `world.ownerDid` if they're currently in `connection.participants`. If they aren't, fall back to `connection.participants.first`, which is the longest-connected player in the room. That handles official studio Worlds and matches where the original creator left early:

### Dart

```dart
String responderFor(WorldConnection<Map<String, dynamic>> conn) =>
    conn.participants.contains(conn.world.ownerDid)
    ? conn.world.ownerDid
    : conn.participants.first;

conn.onMessage.listen((event) {
  final msg = event.message;
  if (msg['type'] == 'request_state' && user.did == responderFor(conn)) {
    conn.sendTo(event.senderDid, {
      'type': 'sync_state',
      'state': currentLiveState,
    });
  } else if (msg['type'] == 'sync_state' && event.isDirect) {
    applyLiveState(msg['state']);
  }
});

if (conn.participants.length > 1) {
  await conn.broadcast({'type': 'request_state'});
}
```

### TypeScript

```ts
const responderFor = (conn: typeof connection) =>
  conn.participants.includes(conn.world.ownerDid)
    ? conn.world.ownerDid
    : conn.participants[0];

connection.onMessage((event) => {
  const msg = event.message as { type?: string; state?: unknown };
  if (msg.type === 'request_state' && user.did === responderFor(connection)) {
    void connection.sendTo(event.senderDid, {
      type: 'sync_state',
      state: currentLiveState,
    });
  } else if (msg.type === 'sync_state' && event.isDirect) {
    applyLiveState(msg.state);
  }
});

if (connection.participants.length > 1) {
  await connection.broadcast({ type: 'request_state' });
}
```

## Going further

You're never locked into Devolve's managed Relay service. Your game can point Worlds at your own WebSocket server in any language, or at player-hosted servers. Browser-to-browser WebRTC support is also planned.

If your game needs server-enforced 3D physics or competitive rules that clients can't cheat, see **[Realtime Physics](/docs/realtime-physics/)** or **[Custom WebAssembly](/docs/custom-wasm/)**.
