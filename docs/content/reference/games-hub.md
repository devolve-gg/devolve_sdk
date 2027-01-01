---
title: Games hub & catalog
description: Permissionless AT Protocol game catalog (gg.devolve.game.catalog), activity feed, and AppView firehose directory endpoints.
---

A game listing is a `gg.devolve.game.catalog` record in the developer's own AT Protocol repository. AppView watches the firehose and builds a searchable directory from the listings it sees.

```text
  Developer                                        AppView (firehose index)
  ─────────                                        ────────────────────────
  devolve publish / HubPublisher.publish()
    ──► blobs + at://<did>/gg.devolve.game.catalog/<tid>
                        │ subscribeRepos firehose
                        ▼
               SQLite directory index
                 ├── GET /v1/games
                 ├── GET /v1/games/{did}/{rkey}
                 ├── GET /v1/worlds?game=<catalog-at-uri>
                 ├── GET /v1/activity
                 └── GET /hub/
```

For the CLI and browser upload workflow, see [Publish your first game](/docs/game-publishing/).

## Which listings appear

AppView indexes records that arrive on its configured firehose. A single PDS feed only covers accounts hosted on that PDS. To index games across multiple PDSes, point AppView at a relay that follows all of them. AppView saves its stream cursor so it can pick up where it left off after a restart.

The publisher website's `/api/games` directory also shows externally hosted listings submitted through the site. It checks the listing's address against the owning PDS and reads the public record directly for display. AppView's `/v1/games` endpoint returns its own index.

## AT Protocol records

### `gg.devolve.game.catalog` (game listing)

Stored at `at://<publisherDid>/gg.devolve.game.catalog/<tid>`:

| Field | Type | Notes |
| --- | --- | --- |
| `name` | string (`1–64`) | **Required.** Display title. |
| `playUrl` | URI (`http`/`https`) | **Required.** Hosted gateway link or external game URL. |
| `updatedAt` | datetime | **Required.** ISO-8601 timestamp. |
| `tagline` | string (`≤ 160`) | One-line summary shown on hub cards. |
| `description` | string (`≤ 4000`) | Full description. |
| `spectateUrl` | URI | Optional read-only watch link. |
| `icon` | blob (`png`/`webp`/`jpeg`, `≤ 256 KiB`) | Square cover art. |
| `cardImage` | blob (`png`/`webp`/`jpeg`, `≤ 64 KiB`) | Optional card thumbnail image. |
| `screenshots` | array of blob (`≤ 8`, `≤ 1 MiB` each) | Optional gallery images. |
| `tags` | array of string (`≤ 8`, `1–24` chars) | Category filters. |
| `players` | `{ min, max }` | Supported player count per World. |
| `version` | string (`≤ 32`) | Release version label. |
| `build` | `com.atproto.repo.strongRef` | Optional pointer to `gg.devolve.game.build`. |

Updating the record via `putRecord` with the previous CID updates the listing in place. Deleting the record removes the listing from the index and returns `404` on detail requests.

### `gg.devolve.game.activity` (cross-game activity feed)

Published by a game's authority account and indexed into `GET /v1/activity`. Each record carries a `game` strongRef, a `kind` such as `result`, `achievement`, or `season`, a `title`, an optional `detail`, a `players` DID list, an optional `spectateUrl`, and an `at` timestamp.

## AppView directory endpoints

Directory reads are public. The canonical `GET /v1/games/{did}/{rkey}` endpoint allows requests from any browser origin. Other directory routes follow the AppView origin allowlist.

| Endpoint | Description |
| --- | --- |
| `GET /v1/games?tag=&limit=&cursor=` | Paginated catalog listings (`limit ≤ 50`), newest first, including `iconUrl`, `screenshots[]`, and `playingNow`. |
| `GET /v1/games/{did}/{rkey}` | Single game detail with `authorityDid` when an authority has been provisioned (`404` if unpublished or unknown). |
| `GET /v1/worlds?game=<catalog-at-uri>` | Public, listed `gg.devolve.world` entries with optional `config` and WebSocket `endpoint`s. Used by `devolve.discoverWorlds()`, with `/v1/sessions` kept as a compatibility alias. |
| `GET /v1/activity?limit=&cursor=` | Chronological activity feed across catalog updates and match events. |
| `GET /hub/` | Built-in HTML games hub page (`CSP script-src 'self'`). |

`playingNow` counts connected slots in managed worlds. AppView combines reports from enrolled runtimes and drops a runtime’s counts after 45 seconds without a fresh sample.

## Publishing a listing programmatically (`package:devolve_publishing`)

```dart
import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_publishing/devolve_publishing.dart';

final me = await DevolveIdentity(nodeUrl: node).ensureGuest();
await HubPublisher().publish(
  HubCredentials(
    did: me.did,
    pdsUrl: me.pdsUrl!,
    accessToken: me.pdsAccessJwt!,
  ),
  GameListing(
    name: 'Rocket Chess',
    tagline: 'Two-minute blitz.',
    playUrl: Uri.parse('https://play.example/rocket-chess'),
    icon: HubImage(iconPng),
    players: (min: 2, max: 2),
    updatedAt: DateTime.now().toUtc(),
  ),
);
```
