# Devolve Game CDN (`apps/game_cdn`)

Stateless, CID-verifying HTTP gateway and sandboxed game player for published games. Fetches game builds and media blobs directly from AT Protocol PDS repos, verifies each file against its SHA-256 CID, and serves it with strict CSP and sandbox headers. The catalog and build may live in separate repositories. Immutable build URLs are cached for one year.

## Environment variables

| Setting | Purpose |
| --- | --- |
| `GAME_ORIGIN` | Public HTTPS origin dedicated to running uploaded games (e.g. `https://cdn.devolve.gg`) |
| `PUBLISHER_ORIGIN` | Separate HTTPS origin for the publisher portal. Required by Node and for agent authorization. |
| `APPVIEW_ORIGIN` | Required HTTPS origin for DID and game moderation. Node uses port 443. |
| `STORAGE_PDS_ORIGIN` | Optional public HTTPS origin of the linked storage PDS advertised to publisher CLIs |
| `WORKER_EXECUTOR_URL` | Optional Worker Runtime HTTPS origin for public build readiness checks |
| `WORKER_SESSION_URL` | HTTPS origin for Relay, Physics, Wasm rooms, and Agent backhaul. Hosting discovery advertises this origin to the publisher CLI. Defaults to `WORKER_EXECUTOR_URL`, then `https://realtime.devolve.gg` for Relay, Physics, and Agent backhaul. |
| `PORT`, `LISTEN_HOST` | Listening address in Node/Docker mode (default `127.0.0.1:8081`) |
| `TMPDIR` | Optional override for Node's writable temporary directory. Allow up to 1 GiB of disk space per process for verified large files. See [temporary storage and request limits](../../docs/content/_self-hosting/self-hosting.md#game-cdn-temporary-storage). |

The publisher CLI reads `GET /.well-known/devolve-hosting` when a user runs `devolve set-host`. The gateway advertises its public service origins there. With a separate API hostname, set `GAME_ORIGIN` on AppView to enable discovery through the API hostname.

Set each origin without a path, query, credentials or fragment. If `APPVIEW_ORIGIN` is missing or invalid, Node refuses to start and the edge runtime returns HTTP 503 for game requests. A failed moderation check prevents the gateway from serving even a cached release.

The agent callback forwards only `state`, `iss`, `code` and `error` to the configured publisher. The browser receives a local plain-text receipt with `Cache-Control: no-store`. The CLI polls the publisher for the result. Exclude callback query strings from access logs.

## Loading and cache behavior

The shell preloads the release entry alongside the player. The build versions
both player scripts together. Node precompresses them at startup and
negotiates Brotli, gzip or identity for compressible release files. It caches
encoded variants of verified immutable files up to 256 KiB in the same
bounded memory cache. Larger files use streaming compression. Edge hosting
relies on the host for transport compression.

A catalog launch checks moderation on every gateway request. When AppView
supplies a matching catalog CID, the gateway can reuse a PDS listing for up
to 30 seconds while the resolved PDS origin also matches. Missing or changed
hints force a new lookup. Firehose lag can delay discovery of an update.

Single byte ranges on verified files return HTTP 206. A cold range still
waits for full CID verification. Node seeks within staged large files. Edge
streams discard preceding chunks and cancel after the requested range.
An archive may provide `stream(scope, release, cid)` returning a
`Promise<Response>` to use the same verification and cache path. Existing
`bytes` implementations still work.

The preview readiness endpoint warms the entry and up to eight critical
files. See the [publisher guide](../../docs/content/publish-a-game/publisher-cli.md#plan-the-first-playable-frame)
for startup hints and browser APIs. Warming applies to the serving cache
and does not guarantee residency in other regions.

## Browser WebAssembly

Include client `.wasm` modules and their JavaScript loaders in the game build as ordinary files. The CDN serves `.wasm` as `application/wasm`. The sandboxed game frame supports WebAssembly compilation and permits blob script elements and blob workers for loaders such as Emscripten. Stylesheets and fonts can load from the game's bundled files. JavaScript string evaluation and inline scripts remain blocked. Server-side modules listed under `worker` run separately in the Multiplayer Runtime.

## Large downloads on the edge

On the edge, PDS files over 1 MiB require a streaming Cache API. The gateway uses `caches.default` or an optional `GAME_BLOB_CACHE` object with `match`, `put` and `delete`. Reserve the origin’s `/.devolve-cache/` namespace for the gateway. The cache must accept streamed writes, store complete objects and return independent response streams. Allow objects as large as the largest published file, up to 256 MiB.

On a miss, the gateway streams the file into a private cache entry and checks its byte count and SHA-256 CID before serving it. The first reader waits for verification. Concurrent requests within one runtime share the download and open separate streams. Entries expire after one day and may be evicted sooner. Small and large files have separate queues. Each queue allows four simultaneous downloads, 32 queued downloads and 64 requests waiting for verification. If capacity runs out or storage cannot return a newly written file, the gateway returns HTTP 503 with `Cache-Control: no-store`.

## Optional storage interface (`ReleaseArchiveStore`)

`apps/game_cdn` requires **no database** by default. Operators who want to cache/retain verified releases or replay receipts outside the creator's PDS can supply any implementation of [ReleaseArchiveStore](lib/src/archive.dart) (R2, S3, Postgres, SQLite, etc.) via the `GAME_ARCHIVE` environment binding.

## Build

From the repository root:

```sh
dart apps/game_cdn/tool/build.dart
```

The build compiles the gateway ES modules (`build/*.mjs`, `worker.mjs`) and browser player scripts (`public/player.js`, `public/player-frame.js`). Build the stateless Docker image with `docker build -f apps/game_cdn/Dockerfile .`.

After building, run `node --test apps/game_cdn/test/gateway_test.mjs` from the repository root.
