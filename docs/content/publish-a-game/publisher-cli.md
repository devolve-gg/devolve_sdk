---
title: Publisher CLI & devolve.json
description: Capture gameplay screenshots, roll back releases, automate CI uploads, configure linked storage, and enable Agent Design Mode.
---

Once you've [published your first build](/docs/game-publishing/), use these
Publisher CLI commands and `devolve.json` options to manage releases, large
asset bundles, automated screenshots and CI pipelines.

## Check an upload offline

Run a dry-run preview to validate `./dist`, scan for accidentally bundled
credentials and inspect each file's size and content ID (CID) without signing in
or uploading anything:

```sh
devolve doctor
devolve check ./dist
devolve preview ./dist --dry-run
```

`maxUploadBytes` counts identical files once; an actual upload transfers even
fewer bytes when unchanged files already exist in a previous build.

## Plan the first playable frame

Run `devolve preview ./dist --dry-run` to see the five largest transfers and
the estimated bytes for the entry page plus declared critical assets. The
estimate uses gzip for compressible files of at least 1 KiB. The browser may
also download scripts or images referenced by your game. The command does
not run the game or discover those dependencies.

To prioritize files, add an optional `startup` object to `devolve.json`.
Use release-relative paths and keep your normal script tags and asset loader.

```json
{
  "format": 1,
  "entry": "index.html",
  "startup": {
    "critical": ["main.js", "engine.wasm"],
    "preload": ["menu.webp"],
    "deferred": ["levels/second.bin"]
  }
}
```

- **critical** warms the gateway cache during preview and requests high
  priority in the browser. Keep this list small.
- **preload** requests low priority. The player skips these hints on
  connections reporting data saver or 2G.
- **deferred** names files the game can fetch on demand. The player leaves
  those requests to your code. An ordinary HTML reference will still load.

Each path must exist, appear once and differ from the entry. The first two
lists allow eight paths each and up to 8 MiB combined before compression.
The hints participate in the release key. Upgrade gateways and runtimes
before publishing builds with hints. Existing releases keep their keys.

When the game accepts input, call `window.devolve?.reportReady?.()` once.
The shell records the local Performance marks `devolve.frameCreated` and
`devolve.ready`. The existing analytics event `loaded` still measures shell
setup. Readiness marks stay in the browser.

For a deferred file, use the player helper to reuse unchanged content across
catalog updates. Check the response status before consuming its stream.

```js
async function loadSecondLevel() {
  const path = "levels/second.bin";
  const response = await (window.devolve?.fetchAsset?.(path) ?? fetch(path));
  if (!response.ok) throw new Error("Could not load the next level");
  return response.arrayBuffer();
}
```

A catalog launch uses a URL containing the file CID. If the current build
has replaced the file, the helper falls back to the original build on a
file mismatch. Direct previews and pinned matches use their own build URLs.

The CLI also generates a 128 × 128 card image from a supplied icon or first
screenshot when it can produce a smaller image within 64 KiB. It preserves
the original artwork. Small or unsupported images use the existing fallback.

## Capture screenshots while you play

Run `preview --capture` to open your uploaded preview in a temporary Chrome or
Chromium window (set `CHROME_EXECUTABLE` if the CLI can't locate your browser):

```sh
devolve preview ./dist --capture
```

Play for roughly 30 seconds (or close the window early). The CLI opens a local
picker with up to eight captured frames. Check them for private details, select
your preferred gallery order, and run the generated command:

```sh
devolve publish DRAFT_ID --screenshots 3,1 --yes
```

Only selected screenshots are uploaded to your listing's repository. If your
listing has no `icon` yet, the first selected screenshot also supplies the hub
thumbnail.

## Find drafts, inspect releases and roll back

List locally saved preview drafts (newest first):

```sh
devolve preview --list
devolve preview --list --game GAME_ID
```

Inspect live games and release history for the active account:

```sh
devolve games
devolve releases GAME_ID
```

To roll a live listing back to an earlier build while keeping the current title,
description, artwork and play link intact, pass the earlier `RELEASE_ID` and the
**current** `listingCid` reported by `devolve releases`:

```sh
devolve rollback GAME_ID --to RELEASE_ID --expect-cid CURRENT_LISTING_CID --yes
```

<a id="enable-managed-realtime"></a>
## Enable Managed Realtime

To opt a published game into Managed Realtime hosting on `devolve.gg` (up to `3` enabled Free Tier games per publisher DID), enable or inspect its grant from the CLI:

```sh
devolve realtime enable GAME_ID
devolve realtime list
devolve realtime disable GAME_ID
```

The first time you run a `devolve realtime` command interactively, the CLI asks you to approve AppView access in your browser and seals the session locally. Subsequent calls (including `--non-interactive --json` runs in CI) reuse that saved authorization automatically.

<a id="manage-official-worlds"></a>
## Manage official Worlds

When your game connects players to [official publisher-owned Worlds](/docs/mmorpg-walkthrough/) (such as persistent MMORPG shards or a shared town hub) instead of letting players create their own tables, publish and manage `gg.devolve.world` records directly from your publisher account:

```sh
devolve world create --game GAME_ID --label "EU-West 1" --capacity 64 --listed --config '{"map":"courtyard"}'
devolve world update WORLD_RKEY --config '{"map":"station"}'
devolve world list --game GAME_ID
devolve world pause WORLD_RKEY
devolve world resume WORLD_RKEY
devolve world delete WORLD_RKEY
```

Omit `--expires-in` for permanent Worlds, or pass `--expires-in 24h` for time-limited events and tournaments.

## Run the CLI from CI or a script

Sign in interactively once and make the same configuration directory and
credential key available to your runner. Pass both `--non-interactive` and
`--json` so the CLI writes a single JSON result to `stdout` and progress logs to
`stderr`:

```sh
devolve --non-interactive preview ./dist --json
devolve --non-interactive publish DRAFT_ID --yes --json
```

On failure, inspect the JSON `code` field (`auth_required`,
`interaction_required`, etc.).

## Where do the files go?

The publishing tools upload each file in your build as an AT Protocol **blob**
and write the file manifest as a `gg.devolve.game.build` record. Your public
listing (`gg.devolve.game.catalog` in your publisher account's repository)
points to that build record by its AT URI and CID—telling the Game CDN both
where to fetch the files and which exact version you published.

Usually, your build lives on the same PDS as your listing. Suppose, however,
that a 3D model in your game is 60 MiB and you're publishing with a Bluesky
account whose single-blob upload limit is 50 MiB. Both the portal and the CLI
let you store the **whole build** on a separate storage PDS while keeping the
listing under your Bluesky identity:

| Your publisher account (e.g. Bluesky PDS) | Your linked storage account |
| --- | --- |
| Game listing (`gg.devolve.game.catalog`), icon and screenshots | Build manifest (`gg.devolve.game.build`), HTML, JavaScript and all assets |

On `devolve.gg`, press Enter when prompted or pass `--upload-bundle-to`
explicitly:

```sh
devolve preview ./dist --upload-bundle-to pds.devolve.gg
```

To use an existing account on your own studio PDS instead, pass both the host
and handle:

```sh
devolve preview ./dist --upload-bundle-to pds.studio.example --handle games.studio.example
```

## Release storage & verification

- **Size limits:** Up to `256` files per build, `256 MiB` per single file, and
  `512 MiB` total build size (subject to the chosen PDS's blob limit).
- **Secret scanning:** `devolve check` and `devolve preview` scan `devolve.json`
  and raw release files for recognizable credential patterns and abort if one is
  found. Always keep secrets out of client builds regardless.
- **Integrity & sandboxing:** The Game CDN verifies every file against its
  published SHA-256 CID before serving bytes, and runs your game inside a
  sandboxed browser frame (`allow-scripts allow-pointer-lock allow-downloads` on
  the shell iframe; asset CSP omits `allow-downloads`). Use relative asset paths
  (or resolve against `document.baseURI`). Each game gets isolated
  `localStorage` and `sessionStorage` (up to 128 keys, 512 UTF-16 code units per
  key, 32,768 per value, and 64 Ki total UTF-16 code units each); use
  [Player content](/docs/player-content/) for durable player-owned assets.

## Configure game services

The publisher infers the service list from `devolve.json` and writes it into the published build manifest.

- `"physics": {}` enables managed physics with ReactPhysics3D. Put any options, such as `allowCustomScenes`, inside this object.
- A `worker` descriptor enables `stateless-worker` (one-shot request/response Wasm calls).
- Adding a `world` policy inside `worker` also enables `stateful-worker` (a live in-memory multiplayer Wasm instance).

Existing `services` lists still work. The publisher adds any services implied by the configuration. Declaring `physics` alone in the list uses the defaults. Explicit worker services still require the corresponding worker configuration.

### Stateless vs. stateful workers

| Service | Config in `devolve.json` | Lifecycle | Typical use cases |
| --- | --- | --- | --- |
| **`stateless-worker`** | `worker.module` + `worker.operations` | Runs once per request with no persistent memory between calls | Turn/move validation, scoring, server-side rules checks, authenticated outbound HTTP calls |
| **`stateful-worker`** | `worker.module` + `worker.world` (implies `stateless-worker` too) | Stays alive in memory while players are connected over WebSockets; ticks at `tickHz` (`0` = event-driven, `1..60` = fixed loop) and saves checkpoints across idle restarts | Live multiplayer servers, turn-based match referees with hidden state, real-time arcade arenas |

**Stateless worker example (`stateless-worker` only):**

```json
{
  "format": 1,
  "name": "My Puzzle Game",
  "worker": {
    "module": "validator.wasm",
    "abi": 1,
    "operations": {
      "verifyScore": {
        "callers": ["player"],
        "capabilities": ["state.read", "state.write"]
      }
    }
  }
}
```

**Stateful worker example (`stateless-worker` + `stateful-worker`):**

```json
{
  "format": 1,
  "name": "Neocycle Arena",
  "worker": {
    "module": "arena.wasm",
    "abi": 1,
    "operations": {},
    "world": {
      "callers": ["player", "guest"],
      "tickHz": 60,
      "capacity": 4
    }
  }
}
```

See [Custom WebAssembly](/docs/custom-wasm/) for writing the Wasm module and [Wasm worker ABI](/docs/worker-abi/) for the full binary interface.

## Declare player collections

Include `playerCollections` in `devolve.json` when your game writes custom
records to player repositories ([Player content](/docs/player-content/)), so
OAuth sign-in can request permission for those collections:

```json
{
  "format": 1,
  "name": "My Chess Game",
  "entry": "index.html",
  "playerCollections": ["com.example.chess.pieceSet"]
}
```

Publishing includes these collections in the build record. The Game CDN and AppView OAuth fallback use that record to request write access to the listed collections and `gg.devolve.world`.

## Upload a release programmatically (Dart)

To integrate build validation and publishing into custom Dart tooling, call
`inspectRelease` and `ReleasePublisher` from
[`package:devolve_publishing`](https://github.com/devolve-gg/devolve_sdk/tree/master/packages/devolve_publishing).
Pass `buildRepo` (or `hostedBuildRepository` via `POST /ident/hosted-publisher`)
when storing build blobs on a separate storage PDS from the publisher's catalog
repository.
