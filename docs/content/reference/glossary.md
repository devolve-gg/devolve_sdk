---
title: Glossary
description: The terms Devolve uses for people, publishing, game hosting, and AT Protocol.
---

## AT Protocol

| Term | Meaning |
| --- | --- |
| **DID** | A stable account identifier such as `did:plc:…`. The account's human-readable handle can change. |
| **PDS** | A Personal Data Server. It hosts an account's AT Protocol repository and the binary files associated with it. |
| **Record** | A structured item in an account's repository, such as a game listing or release. |
| **Lexicon** | A schema that describes the allowed fields in a record or the interface of an AT Protocol API. |
| **Blob** | A binary file on a PDS, such as an image, audio file, or Wasm module. |
| **AT URI** | The address of a record in an AT Protocol repository. |
| **CID** | A content identifier that verifies the exact contents of a record or blob. A record reference can pair its AT URI with a CID to pin a specific version. |

## People and permissions

| Term | Meaning |
| --- | --- |
| **Player** | Someone playing a game. A game can accept a signed-in player or offer guest access. |
| **Game developer** | Someone who makes a game or integrates Devolve features. |
| **Game publisher** | The person or team that controls the AT Protocol account that owns a game's listing. The listing lives under that account's DID. |
| **[World owner](/docs/worlds/)** | The player or publisher whose account holds the World definition. They can change its settings or delete it. The game decides what powers they have during play. |
| **Devolve Server Admin** | The person who runs a Devolve installation. They configure services, manage infrastructure credentials and backups, and deploy updates. |

## Publishing and playing

| Term | Meaning |
| --- | --- |
| **Build** | The files that make up a version of a browser game, including its HTML entry page, code, and assets. |
| **Publishing page** | The [publisher portal](https://devolve.gg/publish/) where a game publisher signs in, uploads a build or enters an existing game link, and manages game listings. The Devolve CLI also supports publishing. |
| **Game listing** | The public entry with the game's name, description, and play destination. The AT Protocol record for it is called a catalog record. |
| **Game release** | A specific uploaded build. The release record pins the browser code, asset references, and any worker module and policy. |
| **Game directory** | The [browse page](/) where players find published listings. |
| **Play link** | The stable URL players share for a hosted game. It opens the release currently selected in the listing. A listing for a game hosted elsewhere uses its existing link. |
| **Preview link** | A URL that opens a specific uploaded release so the publisher can try it before updating the public listing. |

## Hosting and multiplayer

| Term | Meaning |
| --- | --- |
| **Devolve installation** | A deployment of Devolve services. Devolve runs the hosted installation. A Devolve Server Admin can also run a self-hosted installation. |
| **Devolve Node (AppView)** | The service that provides player identity and indexes public game and world records for discovery. |
| **Game Gateway** | The web service that serves uploaded games, verifies release files against their content IDs, and connects browser games to hosted services. |
| **[World](/docs/worlds/)** | A shareable destination within a game, stored at `at://<ownerDid>/gg.devolve.world/<rkey>`. It identifies the game, capacity, discovery listing (`listed`), admission rules (`inviteHash` / `allowedDids`), lifecycle `status`, optional `expiresAt`, and optional owner-managed `config`. |
| **[World status](/docs/creating-worlds/#world-status)** | The owner sets `active` or `paused` in the `gg.devolve.world` record. Once an optional `expiresAt` deadline passes, the effective status is `expired`. |
| **WorldInstance** | A live in-memory instance of a World running while players are connected. An active World can exist with no running `WorldInstance`. |
| **WorldModule** | The live server code plugged into a `WorldInstance`, such as the built-in `RelayWorldModule`, native `PhysicsWorldModule`, a sandboxed `WasmWorldAuthority`, or a custom Dart server module. |
| **[World state](/docs/updating-world-state/#where-state-lives)** | Live state stays in memory while players are connected. Saved state lives in `world.config`, custom records in player or Game Authority repositories, private Wasm `on_restore` checkpoints, or an external database. |
| **World endpoint** | The WebSocket URL a client opens to join a World capability (`/relay/<ownerDid>/<rkey>`, `/physics/<ownerDid>/<rkey>`, `/wasm/<ownerDid>/<rkey>`, or default `/play/<ownerDid>/<rkey>`). |
| **Multiplayer Runtime** | The Devolve service that hosts live `WorldInstance`s for the managed Relay service, Realtime Physics (`ReactPhysics3D`), and sandboxed Wasm modules. |
| **`stateless-worker`** | A sandboxed Wasm worker (`worker.operations` in `devolve.json`) that runs once per request with no persistent memory between calls (e.g. move/score validation). |
| **`stateful-worker`** | A sandboxed Wasm worker (`worker.world` in `devolve.json`) that stays alive in memory while players are connected over WebSockets, ticking at `tickHz` (`0` = event-driven, `1..60` = real-time loop) with optional checkpoints. |
| **[Game authority DID](/docs/worlds/#game-authority)** | The AT Protocol account whose repository holds a hosted game's official game-defined records. Worlds of the same game share this identity. |
| **Authority service** | A private process (`node authority`) that creates game accounts, keeps their credentials and private checkpoints in `authority.db`, and writes official records on behalf of the Multiplayer Runtime. |
| **Play ticket** | A short-lived, single-use credential for one player's connection to a specific world on a compatible realtime server. |
| **Devolve SDK** | Libraries and a protocol for connecting to worlds and using player identity. |


