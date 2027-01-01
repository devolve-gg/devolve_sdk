---
title: Creating & Joining Worlds
description: Create a World, control who can find and join it, share play links, connect to live services, and manage World status.
---

A **World** is a shared destination inside a game, like a chess table or a private co-op lobby. In its most basic form, a World should be treated like a URL - there isn't necessarily anything "in" it, it's just a URI.

Anyone can create a World simply by writing a `gg.devolve.world` record to their repository. The SDK exposes a convenient interface to do this on behalf of an [`AuthenticatedUser`](/docs/accounts/).

<a id="official-publisher-worlds"></a>
> If you don't want player-created Worlds (for example, you only want to support "official" MMORPG shards), you can create Worlds under your own publisher account with `devolve world create` instead. See the **[MMORPG walkthrough](/docs/mmorpg-walkthrough/)**.

In the SDK, Call `user.createWorld(...)` to create a World and `world.createPlayLink()` to get a link players can share:

### Dart

```dart
// A public World anyone can discover and join (no expiry):
final table = await user.createWorld(
  label: 'Friday Chess',
  capacity: 8,
  listed: true,
);

// A private, invite-only match with a 24-hour deadline:
final privateMatch = await user.createWorld(
  capacity: 2,
  requireInvite: true,
  lifetime: const Duration(hours: 24),
);
final inviteLink = privateMatch.createPlayLink();
```

### TypeScript

```ts
// A public World anyone can discover and join (no expiry):
const table = await user.createWorld({
  label: 'Friday Chess',
  capacity: 8,
  listed: true,
});

// A private, invite-only match with a 24-hour deadline:
const privateMatch = await user.createWorld({
  capacity: 2,
  requireInvite: true,
  lifetimeSeconds: 86_400,
});
const inviteLink = privateMatch.createPlayLink();
```
Remember, *everything on AT Protocol is public*. `listed: false` does *not* make the World private, it is just a request to other clients or directories (like our games portal) not to broadcast the world openly.

Likewise, on their own, `requireInvite: true` and `allowedDids` are just fields on a public record. They only restrict access when the server or client players connect to actually enforces them:

- `requireInvite: true` puts a secret in the `#invite=…` part of the link from `createPlayLink()`, while storing only a hash of that secret in the public record. Players need that link to get in.
- `allowedDids` restricts live joins to a specific list of player accounts (the World owner is always allowed).

If you use our managed multiplayer services ([Relay](/docs/relay/), [Physics](/docs/realtime-physics/), or [Custom WebAssembly](/docs/custom-wasm/)), **our runtime enforces both automatically** before letting a player connect. If you run your own backend server (or an asynchronous client-only game) instead, it's up to *your* server or client to check those fields. Neither option hides public AT Protocol records, so if your game has truly secret state (like each player's hidden hand of cards), keep that state inside a [Custom WebAssembly](/docs/custom-wasm/) worker or on your own server rather than in public account records.

`lifetime` is an optional expiry date (leave it out if you want the World to stay open indefinitely), `capacity` sets how many browser tabs can be connected at once (`1..64` on our managed platform; see [limits & quotas](/docs/limits/)), and `config` lets the World owner attach initial settings like a map name or match rules.


## 2. Find a World

Players usually arrive at a World in one of three ways:

1. **From a play link** (`?world=<ownerDid>/<rkey>`, optionally `#invite=<secret>`). Check `devolve.hasWorldLink(url)` when your game starts, then call `devolve.resolveWorldLink(url)` to get the `World` (carrying its invite secret).
2. **From the public directory.** Call `devolve.discoverWorlds()` to list open, listed Worlds for your game. Pass `ownerDid: devolve.publisherDid` if you only want to show your own official Worlds.
3. **By a known AT URI.** Call `devolve.getWorld('at://...')` if your game connects straight to a fixed official World or a saved bookmark.

## 3. Connect to a World

<a id="find-a-public-world"></a>
<a id="is-there-a-seat-available"></a>
What you do next depends on the kind of game you're building:

- **Turn-based or asynchronous games** don't need a live connection at all. Just read and write [World State](/docs/updating-world-state/) directly on the `World`.
- **Live multiplayer games** can connect to one or more of our managed services using the same `World`:
  - **[Relay](/docs/relay/):** `user.connectRelay(world)`
  - **[Physics](/docs/realtime-physics/):** `user.connectPhysics(world)`
  - **[Custom WebAssembly](/docs/custom-wasm/):** `user.connectWasm(world)`

Here's a typical startup flow for a live game using the Relay. If the player opened a play link, resolve it to a `World`; otherwise pick an open public one, then connect:

### Dart

```dart
final World? world;
if (devolve.hasWorldLink(Uri.base)) {
  world = await devolve.resolveWorldLink(Uri.base);
} else {
  final openWorlds = await devolve.discoverWorlds(limit: 20);
  world = openWorlds.isNotEmpty ? openWorlds.first : null;
}

if (world != null) {
  final connection = await user.connectRelay<Map<String, dynamic>>(world);
  startMatch(connection);
}
```

### TypeScript

```ts
let world = null;
if (devolve.hasWorldLink(window.location.href)) {
  world = await devolve.resolveWorldLink(window.location.href);
} else {
  const openWorlds = await devolve.discoverWorlds({ limit: 20 });
  world = openWorlds[0] ?? null;
}

if (world) {
  const connection = await user.connectRelay(world);
  startMatch(connection);
}
```

Always handle join errors: a World can fill up, pause, or expire between `discoverWorlds()` and joining. Each join also re-checks the World record directly on its owner's PDS, so an untrusted link can't redirect players to an attacker's server.

## 4. Pause, resume, or delete a World

<a id="world-status"></a>
<a id="managing-a-world"></a>
<a id="setting-a-deadline"></a>
<a id="replace-or-revoke-invitations"></a>
Every World is in one of three states:

- **`active`** — open for joins (even when nobody is connected or all slots are full).
- **`paused`** — the owner has temporarily paused joins without breaking existing play links.
- **`expired`** — the optional `expiresAt` deadline has passed, so new joins are refused.

The owner can pause, resume, update settings or `config` (including rotating the invite secret with `rotateInvite: true`), or delete the World at any time. Expiring or deleting a World only closes the destination; any saved player items or [persisted state](/docs/updating-world-state/) in other records stay intact.

### Dart

```dart
await user.pauseWorld(privateMatch);
await user.resumeWorld(privateMatch, clearExpiry: true);
await user.deleteWorld(privateMatch);
```

### TypeScript

```ts
await user.pauseWorld(privateMatch);
await user.resumeWorld(privateMatch, { clearExpiry: true });
await user.deleteWorld(privateMatch);
```

<a id="whats-in-a-world-definition"></a>
## Under the hood: the World record

`user.createWorld` writes a `gg.devolve.world` record at `at://<ownerDid>/gg.devolve.world/<rkey>` (including optional `config` for initial map, rules, or physics settings):

```json
{
  "$type": "gg.devolve.world",
  "game": "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3k2a222222223",
  "label": "Friday Chess",
  "hosting": "managed",
  "endpoint": "wss://realtime.devolve.gg/play/did:plc:bbbbbbbbbbbbbbbbbbbbbbbb/3k2a222222224",
  "listed": true,
  "status": "active",
  "capacity": 8,
  "config": {
    "timeControl": "300+3"
  },
  "createdAt": "2026-12-18T18:00:00Z"
}
```
