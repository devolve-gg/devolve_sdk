# Devolve SDK

[devolve.gg](https://devolve.gg) is a platform for creating, publishing and integrating online games. 

With devolve, *players and developers stay in control*.

For players, you own your achievements, your creations and your loot. If you create something in one game, you should be free to take that to another game.

For developers, you aren't forced into a walled garden. You keep control over what you publish.

## How Does It Work?

Consider an online chess game where users can craft their own 3D chess pieces. Whenever two users play a match, they each see the other users' pieces.

Traditionally, each player's chess set would be stored on a centralized server. If the game developer shutters the server, that chess set is gone forever.

With devolve, players can store their chess sets *on their own platform*. What's more, they can take that chess set to a *completely different game* made by a *completely different developer*. Imagine seeing your hand-crafted chess set in the chess game, then the exact same set in your house in Second Life. 

devolve has been designed atop the [AT Protocol](https://atproto.com/) to give players and developers the freedom to do this. Player-created assets are stored on player-controlled infrastructure. Likewise, developers can publish games to their owned infrastructure. Match-making, multiplayer, persistent worlds, user-generated content - everything can be decoupled and run independently if needed.

Remember that *all games and all content are public*.  

## Getting Started

[devolve.gg](https://devolve.gg) is where we run our own "official" devolve instance. We allow (almost) anyone to publish games, and we also provide a curated feed of games for players to discover and share new games.

### For Players

For players, the simplest way to get started is to head to [devolve.gg](https://devolve.gg), find a game you like, and start playing!

Many games support anonymous instant play out of the box, so you won't need to login or create an account. 

Some games will create a temporary account for you, secured by keys stored locally in your browser. This is so anything you create inside a game - like your own chess set in atchess - will stay accessible as long as you still have access to your browser (and you don't clear your browser cache!).  

You can later create or sign in with a [devolve.gg](https://devolve.gg) account or other ATProto account (like Bluesky) and migrate the data from your temporary account to your real account. This makes sure you can keep all your game data accessible, even if you clear your browser cache. 

### For Developers

Publish a game with your did:plc account through the [web portal](https://devolve.gg/publish/) or the [Devolve CLI](apps/publisher_cli/README.md#build-from-source).

First, let's clarify what *game* and *publishing* means for a developer. This is important to understand what data lives where.

At the moment, a *game* means a browser-based game (but this is not an inherent limitation - native games are on the roadmap).

A *game* refers to two things:
1) **The Build**: the actual game file(s) (and a manifest that lists out these files), sent to a user's browser so they can play the game, 
2) **Listing**: a public listing that contains the game’s title, play URL, optional details like an icon and description, and a pointer to your published version of (1).

The listing always lives as a record on *your* PDS. If you publish under your Bluesky account, the listing lives on the Bluesky PDS; if under a [devolve.gg](https://devolve.gg) account, it lives on the devolve PDS. If you maintain your own PDS, this will live on your PDS.

The Build, however, can't always live on your PDS. This is because some servers (like Bluesky) limit blobs to 50MiB; if your game needs to ship a larger file, you won't be able to use Bluesky.

In this case, the [devolve publisher CLI](apps/publisher_cli/README.md) and the [publisher portal](https://devolve.gg) allow you to specify *another* PDS for hosting blobs. Your game listing will then point to a bundle on this separate PDS. 

For simple single player games, that's all you really need to know. Publish your game, share the link with your players, and you're all set.

#### Persistent state

But most games also need to persist some kind of state. Players want to save their progress, store the custom chess sets they craft, and so on. All of this data needs to live somewhere.

If this data can be public, Devolve encourages games to store records in each player’s AT Protocol repository. Bear in mind that anyone can read those records. Currently devolve does not support private repositories, but this may be added in future. If you need private persistence, you'll need to implement your own.

To persist data in the user's repository, you (the developer) define your game's save format as an ATProto lexicon, and you determine when your game reads/writes those records.

You can write directly to the player's PDS or use the [Devolve client SDK](docs/content/devolve-sdk/player-content.md). Guests and signed-in players share the same save and load API.

```dart
// Publish player's move in her own repo using the existing SDK API.
await player.publicRecords('com.example.chess.move').save(
  'match42.1',
  {'move': 'e2e4'},
  createOnly: true,
);

// Poll opponent's PDS/repo for their move (only their DID is needed).
final opponentMoves = devolve.publicRepo(opponentDid).collection('com.example.chess.move');
final reply = await opponentMoves.watch('match42.2').whereType<PlayerRecord>().first;

final move = reply.value['move'] as String;
if (board.isLegalMove(move)) board.applyMove(move);
```

As mentioned above, the devolve client SDK also allows you to create guest ATProto identities for players, either on the devolve.gg PDS or your own self-hosted PDS.

With this approach, your game can persist state for an instant-play user directly to the guest's repository. The SDK also allows user to subsequently sign in with another ATProto account like Bluesky, link the two accounts and migrate the guest repository to the user's "real" repository.

#### Multiplayer state

A game like chess only has two players, and there's no hidden state. Both players know how many pieces are on the board, and where they are, at any given point in time.

This makes it feasible for each player to upload a record of each move to their own PDS.

Your opponent could hack or spoof their game client to publish an illegal move. But it's easy enough for *your* game client to detect this and refuse to accept it.

However, some games need to coordinate between more than two players. Some games involve hidden state; in a poker game, for example, each player knows what cards *they* hold, but not what cards the *other* players hold. Publishing directly  this approach. A trusted intermediary is needed to check that clients aren't cheating, or to do more complicated work, like server-side physics.

devolve lets publishers ship WASM modules inside their game bundle to act as this trusted intermediary (in other words, the server).

Each module runs inside devolve.gg's shared `multiplayer_runtime` in a zero-import Wasmtime sandbox. You can ship multiple WASM modules, and the game (or the player) can decide which to use at runtime. For example, if a player chooses an unranked chess match, a simple module might be enough to just relay each player's moves to the other player without actually verifying each move or the game state. A ranked match, on the other hand, might require a module that also checks for illegal moves, maintains an independent timer, and so on.

So your server module can persist its own state, devolve also provisions a did for your game on the devolve PDS (or, if you're self-hosting, your hosted PDS). Game publishers and players always use their own AT Protocol accounts. We call this the 'game authority' did.

[Game authority accounts and credentials](docs/content/_self-hosting/self-hosting.md#game-authority-and-moderation-services)

See the [SDK overview](docs/content/key-concepts/sdk.md) for the available client libraries.

For details on how to implement and publish your own module, see [Wasm worker ABI](docs/content/reference/worker-abi.md).

## Games and worlds

A **game** is the publisher's catalog listing and releases. A **World** is
a destination players can share within that game. Its address identifies
the owner's `gg.devolve.world` record, which links to the game, sets the
rules for joining, and can carry owner-managed `config` (such as initial
map settings or physics colliders). Hosted Wasm games store private
sleep/wake checkpoints in `authority.db` and publish official public
records under the game authority's repository.

[Game publishing and storage](docs/content/publish-a-game/game-publishing.md) · [World ownership and access](docs/content/key-concepts/worlds.md) · [Server hosting and connections](docs/content/_self-hosting/world-runtime.md)

## Quickstart

- [Write a custom Dart server](docs/content/_self-hosting/world-runtime.md#writing-a-custom-dart-server)
- [Connect a Dart client](docs/content/devolve-sdk/multiplayer/relay.md#dart)
- [Connect a TypeScript client](docs/content/devolve-sdk/multiplayer/relay.md#typescript)

## Games hub

[Games hub & catalog](docs/content/reference/games-hub.md) covers publishing a listing with the SDK, finding games, and showing match results in the activity feed.

## Repository layout

Runnable services and tools live in `apps/`. Reusable Dart libraries live in `packages/`.
The package dependency graph is enforced by [`tool/check_dependencies.dart`](tool/check_dependencies.dart).

### Packages (`packages/`)

| Package | Platform | Dependencies | Role |
| :--- | :--- | :--- | :--- |
| [`packages/devolve_worlds`](packages/devolve_worlds) | VM, Web JS, Web Wasm | *(none)* | Published world identifiers and records shared by directory readers and realtime hosts. |
| [`packages/devolve_core`](packages/devolve_core) | VM, Web JS, Web Wasm | `devolve_realtime` | Guest identity, the `Devolve` facade and compatibility exports for realtime clients. |
| [`packages/devolve_animation`](packages/devolve_animation) | VM, Web JS, Web Wasm | `devolve_core`, `devolve_realtime` | Opt-in Animation Workshop — portable clip evaluator, articulated rig & GLB reader, Design Mode tools, and ATProto record storage. |
| [`packages/devolve_publishing`](packages/devolve_publishing) | VM, Web JS, Web Wasm | *(none)* | **Publishing SDK** — ATProto catalog and build records, directory reads, release validation, uploads, secret scanning, and promotion. |
| [`packages/devolve_oauth`](packages/devolve_oauth) | Native (`dart:io`) | [`atproto_oauth_client`](https://github.com/HolotypePteLtd/atproto_oauth_client) | Web-server OAuth (`AtprotoAuthProvider`), native redirects (`OAuthLoopback`), and DNS-pinned HTTP (`DidWebClient` / `SafeHttpClient`). |
| [`packages/devolve_realtime`](packages/devolve_realtime) | VM, Web JS, Web Wasm (client), native (server) | `devolve_worlds` | World engine, transports, resumable world client and agent pairing. The native entry point adds hosting, supervision and admission. |
| [`packages/devolve_typescript_sdk_generator`](packages/devolve_typescript_sdk_generator) | Build tool → JS/TS | `devolve_animation`, `devolve_core`, `devolve_realtime` | Dart-built npm SDK (`devolve-sdk`) generator with TypeScript declarations. |

### Apps (`apps/`) & Docs

| App / Directory | Dependencies | Role |
| :--- | :--- | :--- |
| [`apps/appview`](apps/appview) | `atproto_oauth_client`, `devolve_oauth`, `devolve_publishing` | **ATProto AppView** (`apps/appview/Dockerfile`) — read-only firehose index (`/v1/games`, `/v1/activity`, `/hub/`), Bluesky OAuth (`/auth/*`), encrypted guest PDS custody, account linking (`/ident/link`), and short-lived play ticket minting (`/ident/play-ticket`). |
| [`apps/multiplayer_runtime`](apps/multiplayer_runtime) | `devolve_publishing`, `devolve_realtime`, `physics_react3d` | **Multiplayer Runtime** (`apps/multiplayer_runtime/Dockerfile`) — serves Relay (`/relay/*`), 20 Hz `ReactPhysics3D` physics (`/physics/*`), sandboxed Wasm worlds (`/wasm/*`, `/play/*`) via `devolve-wasm-host`, and `/agent/*` MCP Design Mode relay. |
| [`apps/game_cdn`](apps/game_cdn) | `devolve_core`, `devolve_publishing` | **Stateless Game CDN** (`apps/game_cdn/Dockerfile` or JS fetch runtime) — serves CID-verified game files from the build repository. |
| [`apps/publisher_cli`](apps/publisher_cli) | `atproto_oauth_client`, `devolve_oauth`, `devolve_publishing` | **Devolve Publisher CLI (`devolve`)** — validate, preview, and publish games from the terminal. |
| [`apps/operator_cli`](apps/operator_cli) | `devolve_publishing` | **Devolve Operator CLI (`devolve-operator`)** — privileged health, moderation, backup, and asset PDS maintenance. |
| [`docs/`](docs) | — | SDK documentation, Jaspr static docs builder (`docs/tool/build.dart`), and protocol/API specs. |

---

## Running the services

[How it fits together](docs/content/_self-hosting/self-hosting.md#how-it-fits-together) · [Run locally](docs/content/_self-hosting/self-hosting.md#running-locally-without-docker) · [Run with Docker](docs/content/_self-hosting/self-hosting.md#running-with-docker--coolify--traefik) · [Operator CLI](apps/operator_cli/README.md)

## Documentation

| Guide | What it covers |
| :--- | :--- |
| [Publishing a game](docs/content/publish-a-game/game-publishing.md) | Uploading, previewing, and publishing builds and Wasm workers to AT Protocol |
| [Games hub & catalog](docs/content/reference/games-hub.md) | Catalog records, firehose index, `/v1/games`, `/v1/activity`, `/hub/` |
| [Client SDK](docs/content/key-concepts/sdk.md) | Client libraries and game integration |
| [Worker ABI](docs/content/reference/worker-abi.md) | Zero-import Wasm world ABI, 48-byte step header, scheduled wakes, targeted sends & kicks, PDS persistence |
| [Shared state worlds](docs/content/devolve-sdk/multiplayer/relay.md) | Native relay setup and byte payloads |
| [Identity & custody](docs/content/reference/identity.md) | Guest ES256 device accounts, AT Protocol OAuth sign-in, play tickets, AES-256-GCM credential custody |
| [Glossary](docs/content/reference/glossary.md) | Roles, services, publishing, and AT Protocol terminology |
| [Self-host Devolve](docs/content/_self-hosting/self-hosting.md) | Service architecture, deployment and configuration |

---

## Developing & testing

See the [contribution guide](CONTRIBUTING.md) for setup and [security policy](SECURITY.md) for private reporting.

```sh
dart tool/check_dependencies.dart
(cd packages/devolve_core && dart pub get && dart analyze && dart test)
(cd packages/devolve_animation && dart pub get && dart analyze && dart test)
(cd packages/devolve_oauth && dart pub get && dart analyze && dart test)
(cd packages/devolve_publishing && dart pub get && dart analyze && dart test)
(cd packages/devolve_realtime && dart pub get && dart analyze && dart test)
(cd apps/appview && dart pub get && dart analyze && dart test)
(cd apps/multiplayer_runtime/wasm_host && cargo test --locked && cargo build --locked)
(cd apps/multiplayer_runtime && dart pub get && dart analyze && dart test)
(cd apps/publisher_cli && dart pub get && dart analyze && dart test)
(cd apps/operator_cli && dart pub get && dart analyze && dart test)
(cd packages/devolve_typescript_sdk_generator && dart pub get && dart run tool/build.dart && npm run typecheck && npm test)
(cd docs && dart pub get && dart run tool/build.dart)
```

## License

The Devolve SDK and platform software use AGPLv3. An additional permission lets you bundle the client SDK with an independent closed-source game. Developers retain the rights they own in published games and assets. Each instance operator handles licensing for the content they host. [Licensing guide](docs/content/reference/licensing.md) · [Full license and client SDK permission](LICENSE)
