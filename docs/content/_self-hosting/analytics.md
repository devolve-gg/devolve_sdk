---
title: Analytics
description: What the Devolve games hub measures, how each count is defined, where the data lives, and what is proposed next — for operators running their own AppView.
---

This page is a specification, not a feature tour. It records what the hub's analytics measure, exactly how each number is defined, where the data lives on your installation, and what is still proposed. The metric sections describe behavior that exists in the code today; the last section describes behavior that does not.

The design reference is [`docs/analytics-plan.md`](https://github.com/devolve-gg/devolve_sdk/blob/master/docs/analytics-plan.md) in the repository. This page is the operator-facing version of it.

## What is measured

The hub has three data sources. All three report to AppView.

| Source | Status | What it observes | Where the code runs |
| --- | --- | --- | --- |
| **Catalog** | Implemented | Game listings, publishers, releases and public Worlds as the AppView indexes them | AppView, from the firehose |
| **Browser play** | Implemented | Launches, frame loads, plays and failures of published games in a player's browser | The game shell served by the game gateway |
| **Runtime** | Implemented | Connected accounts, occupied Worlds and slot usage on enrolled runtimes | The multiplayer runtime |

Each source has its own coverage rules. A number is never presented as more than it is: a day with no data reads as `unavailable`, not zero, and the response says which source produced it.

### Catalog metrics

Counted from the AppView's own directory index. The directory's eligibility rules apply: blocked games and publishers, tombstones and unlisted records are excluded.

| Metric | Definition |
| --- | --- |
| `published_games` | Distinct current catalog AT URIs the AppView accepts, including external listings and soft-hidden games. |
| `listed_games` | The subset of `published_games` that appear in the public feed. |
| `publishers` | Distinct repository DIDs of those catalog records. A linked storage PDS, game authority or World owner does not become a publisher by hosting data. |
| `new_games` / `new_publishers` | First observation of an eligible catalog URI or publisher DID since measurement began. A game that is removed and restored is not new twice. |
| `releases` | A change in the validated build reference (URI and CID) on a catalog record. Renames, icons and metadata edits do not count. |
| `unpublished` | Catalog URIs whose record was deleted (tombstoned) on the day. |
| `blocked_games` | Games currently blocked by the operator's moderation policy. |
| `active_public_worlds` | Public World definitions for eligible games that currently allow play, including full and dormant Worlds. Reported as **indexed**; the index cannot see Worlds it never received. |

When the hub is first enabled, every existing record is recorded as a **baseline**. Baseline records are counted in `published_games` but never in `new_games`, and no history is invented for days before the baseline. Days before measurement began are `unavailable`.

### Browser play metrics

Counted from reports the game shell sends while a published game is being played. These are **per game**: every browser metric requires a `game=` scope.

| Metric | Definition |
| --- | --- |
| `launches` | First visible mount of the published shell. One per page load; a reload is a new launch. |
| `loaded_frames` | The game's entry page was fetched and the frame loaded. A frame can load and the game still fail afterwards. |
| `plays` | The loaded frame accumulated **10 seconds with the page visible**. Counted once per launch. This is an engagement estimate that includes signed-out and single-player sessions. |
| `failed_launches` | An explicit entry-fetch or shell-setup failure. Terminal for the launch. |
| `unresolved_launches` | A launch with no `play` or `failed` report after **60 seconds**. Reported separately; it is not a failure. |
| `play_load_p95` | 95th percentile of shell navigation start to frame load, from a fixed histogram. Null when there were no samples. |

A launch belongs to the UTC day its `launch` event was **received by the AppView**, not the day a later stage arrived. A launch at 23:59:50 whose play arrives at 00:00:03 is one launch on the earlier day. The shell's clock is never trusted; it has none.

Only launches of **published catalog builds** are counted. The gateway names the game URI and build CID in the shell it serves, and the AppView drops any report whose (game, CID) pair does not match the directory's current build reference. Previews, replay routes, direct build routes and internal page navigation send nothing.

### Runtime metrics

Counted from samples enrolled runtimes send about the Worlds they host. These are **installation-wide**: they have no `game=` scope, and a runtime's World keys are opaque to AppView. Every enrolled runtime reports on an aligned **15-second** boundary, carries observations made between samples as a delta, and sends an explicit empty sample that means zero.

| Metric | Definition |
| --- | --- |
| `connected_accounts` | Distinct verified DIDs currently connected across reporting runtimes. One account in two Worlds, or on two runtimes, counts once. |
| `active_accounts` | Distinct verified DIDs with a connected peer at any time during the UTC day, from the day's key set. |
| `occupied_worlds` | Distinct Worlds with at least one connected peer in the latest live sample. A reserved reconnect slot counts as zero. |
| `worlds_used` | Distinct Worlds with a connected peer at any time during the UTC day, including short visits. |
| `connected_slots` | Open peer connections now across reporting runtimes. |
| `peak_slots` | Highest installation-wide simultaneous connected count at one sample boundary during the UTC day. Never a sum of per-runtime peaks. |

The first three are **live** metrics: a closed day reports the level it closed at, and today reports the latest recorded level (`partial`). The other three are day totals written by the rollup (`partial` while open, `complete` once finalized).

All six are **also attributed per game** for the publisher view: the four world-level ones (`occupied_worlds`, `worlds_used`, `connected_slots`, `peak_slots`) from the `game` the runtime reports on each World, and the two account ones (`connected_accounts`, `active_accounts`) from the `accountGames` lists the runtime sends. Both are only as good as the runtime's label: a World hosted with no catalog game counts installation-wide and for no game, and an account seen only in such a World counts for no game. An account in two games counts once for each, and once installation-wide. In the operator view all six stay installation-wide.

A runtime reports **only pseudonymous keys**: an account or World becomes a 16-byte HMAC derived from the installation-wide daily secret the AppView issued for that UTC day, never a DID or World address. The secret rotates at UTC midnight and is discarded after the correction window (the previous day is kept). The runtime keeps the secret in memory only. A seat waiting out its reconnect grace is a reservation, never a connected or occupied peer.

A source (one enrolled runtime, identified by its worker token) leaves the live counts after **45 seconds** without a report; a dropped report does not flap the numbers. A fresh source that reported an empty sample contributes a real zero, while a source that never reported is not counted. A day with no runtime sample at all is `unavailable`, never zero.

A gap in a runtime's sample sequence within one boot — samples that never arrived — is counted, not hidden: the skipped sequence numbers are recorded per source and logged (`analytics: runtime <source> missed N sample(s)`). A restart sets a new boot and starts from zero, so a restart is not reported as a gap. The count is not exposed through an API; it is an operator-visible signal in the log and in `analytics_runtime_boot.missed`.

## Where the data lives

Analytics uses a separate SQLite file, `analytics.db`, in AppView's `dataDir` next to `identity.db` and `directory.db`. It is written only by AppView and is safe to exclude from backups you intend to restore from, since none of it is required for the directory or identity to function.

| Table | Holds | Retention |
| --- | --- | --- |
| `analytics_catalog_daily` | One row per (day, metric) for catalog metrics | 13 months |
| `analytics_play_daily` | One row per (day, game) with launch/loaded/play/failed/unresolved counts and the load histogram | 13 months |
| `analytics_play_event` | Raw browser events, deduplicated on `(launch, kind)` | 24 hours |
| `analytics_world_snapshot`, `analytics_level` | Per-minute catalog level and World counts | 48 hours |
| `analytics_first_seen`, `analytics_meta` | Baseline and first-seen keys; rollup bookmarks | Indefinite |
| `analytics_runtime_daily` | One row per (day, metric) for the runtime day totals | 13 months |
| `analytics_runtime_key` | The daily pseudonym secret per UTC day | Until the day after it rotates |
| `analytics_runtime_boot` | The current boot, sequence and missed-sequence count per enrolled runtime | Until the source goes stale |
| `analytics_runtime_receipt` | Deduplication keys `(source, boot, seq)` | 24 hours |
| `analytics_runtime_live_world`, `analytics_runtime_live_account` | The latest live sample per source | Until the source goes stale |
| `analytics_runtime_live_account_game` | The accounts connected in a game's World right now, per source | Until the source goes stale |
| `analytics_runtime_game_seen` | Distinct Worlds and accounts per (day, game) | 13 months |
| `analytics_runtime_seen` | Distinct account/World keys observed during a day | 13 months |
| `analytics_runtime_boundary` | Per-boundary connected/reserved counts per source, for peaks | 48 hours |
| `analytics_runtime_level` | Per-minute installation-wide live levels | 48 hours |
| `analytics_runtime_game_boundary` | Per-boundary connected/reserved counts per `(source, game)` | 48 hours |
| `analytics_runtime_game_level` | Per-minute live levels per game | 48 hours |
| `analytics_runtime_game_daily` | One row per `(day, game, metric)` for per-game runtime day totals | 13 months |

The raw browser events are kept only long enough to recompute a day that is still open. The per-day summary outlives them and is what the API serves for closed days. The runtime receipt and live tables follow the same rule: dedup keys outlive a retry, and only summaries survive a closed day.

Nothing in `analytics.db` identifies a player. Browser events carry a random 128-bit launch ID the shell generates per page load and discards; there is no cookie, no persistent browser ID and no IP address stored. The requesting address is used for the throttle and then dropped — and for a proxied report that address is the gateway's, not the player's (see "How browser events arrive"). Runtime samples carry only pseudonymous 16-byte HMAC keys derived under the daily secret; AppView never sees a DID or World address for them.

## How to enable it

Analytics is on whenever the `hub` block is enabled, and can be turned off on its own with `hub.analytics.enabled: false`. With it off, the directory still indexes and serves games, but no collector, rollup or `analytics.db` is opened: `POST /v1/play-events` answers `503 unavailable` (the shell ignores it, as it ignores every collector answer), the internal worker play-event and runtime-sample routes are `404`, and both analytics queries answer `503 unavailable`. Nothing already stored is deleted; the file is simply not opened.

```json
{
  "hub": {
    "firehoseUrl": "wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos",
    "analytics": {
      "enabled": true,
      "browserReporting": true,
      "runtimeNodes": ["runtime"]
    }
  }
}
```

Browser play reporting has its own switch, `hub.analytics.browserReporting` (default `true`). Set it to `false` to stop the game shell posting play events while leaving the runtime collector, the rollups and the stored rows in place — the shell simply sends nothing at all. The gateway reads it from the `GET /v1/moderation` response (see "Turning browser reporting off" below); no gateway redeploy is needed.

`hub.analytics.runtimeNodes` names the worker node IDs (the names in `WORKER_INTERNAL_TOKENS`) that count as runtimes. Absent, every node with a worker token is treated as one — the behaviour before the setting existed, and still the default. With a list: only those nodes may post runtime samples (any other authenticated worker gets `403 not_a_runtime`), only those nodes receive the daily pseudonym secret in their moderation snapshot, and a closed day is `complete` only when every listed node reported it — a day where one was down is `partial`, not a quietly low complete day. Both the sample route and the moderation snapshot are the ones already described; nothing else changes. A name with no matching worker token fails startup, because a runtime that can never authenticate would make every day `partial`.

The browser collector additionally needs the game gateway to reach AppView, because the shell posts to a same-origin path that the gateway proxies. See [Game CDN origins](#game-cdn-origins) for `APPVIEW_ORIGIN`.

The runtime collector needs AppView to serve the worker internal routes (`WORKER_INTERNAL_TOKENS`) and at least one runtime pointed at it with `WORKER_MODERATION_URL` / `WORKER_MODERATION_TOKEN`, whose token matches a `WORKER_INTERNAL_TOKENS` entry. That same poll delivers the daily pseudonym secret in the moderation snapshot's `analyticsDayKeys`. Runtime samples are posted to the same origin; if you run a separate moderation reader (`node moderation`), point `WORKER_MODERATION_URL` at AppView itself for runtime reporting, because the standalone reader has no analytics store and does not serve the sample route. `hub.analytics.runtimeNodes` is only read by AppView, not by that standalone reader.

## Reading the data

There are two read routes, both behind a signed-in session: **`GET /operator/analytics`** for installation-wide figures behind the operator session, and **`GET /v1/publisher/analytics`** for one publisher's own games. There is no public analytics endpoint.

### `GET /operator/analytics`

Returns one daily series. Requires an operator bearer token (`Authorization: Bearer …`), obtained through the operator login flow described in [Enable AppView OAuth](#enable-appview-oauth).

| Parameter | Required | Meaning |
| --- | --- | --- |
| `metric` | Yes | One of the metric names above. |
| `from` | Yes | First UTC day, `YYYY-MM-DD`, inclusive. |
| `to` | Yes | Last UTC day, `YYYY-MM-DD`, **exclusive**. |
| `bucket` | No | Must be `day` (the only bucket). |
| `game` | For browser metrics | Full catalog record URI (`at://did/gg.devolve.game.catalog/<tid>`). Refused on catalog and runtime metrics. |

The range is bounded (`analyticsMaxRange`, 400 days). Responses are `Cache-Control: no-store`.

```sh
curl -fsS -H "Authorization: Bearer $OPERATOR_TOKEN" \
  'https://node.example.com/operator/analytics?metric=plays&from=2026-12-02&to=2026-12-04&game=at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3kzaaaaaaaaaa'
```

```json
{
  "scope": "game",
  "game": "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3kzaaaaaaaaaa",
  "metric": "plays",
  "unit": "count",
  "source": "browser",
  "bucket": "day",
  "asOf": "2026-12-03T12:00:00.000Z",
  "points": [
    { "start": "2026-12-02T00:00:00.000Z", "value": null, "coverage": "unavailable" },
    { "start": "2026-12-03T00:00:00.000Z", "value": 1, "coverage": "partial" }
  ]
}
```

`source` is `directory` for catalog metrics, `browser` for browser metrics and `runtime` for runtime metrics.

### `GET /v1/publisher/analytics`

The same series shape, for a signed-in **publisher** reading one of their own games. Same parameters and same response, with four differences:

| Difference | Why |
| --- | --- |
| **Browser metrics and the per-game runtime ones.** `metric` may be `launches`, `loaded_frames`, `plays`, `failed_launches`, `unresolved_launches`, `play_load_p95`, or `connected_accounts`, `active_accounts`, `occupied_worlds`, `worlds_used`, `connected_slots`, `peak_slots`. Catalog metrics describe the whole installation, so none of those can be scoped to a publisher. |
| **`game` is required**, and its publisher DID must be the session's. | The publisher comes from the session, never from a request parameter. A game owned by anyone else is refused with the same `403` whether or not it exists, so the route cannot be used to probe for other publishers' games. |
| **Completed UTC days only.** `to` is clamped to today, so today's open day is never served. A range that contains no completed day returns `points: []`. | A running count would change under the reader. |
| **Small-audience days are withheld.** | See below. |

**Suppression.** A day whose audience is under **five** comes back with `value: null` and `coverage: "suppressed"`, for **every** metric on that day — not just the one that carried the audience. For the browser metrics the audience is the day's `launches`; for the per-game runtime metrics it is the day's `active_accounts` (distinct accounts), which is the design's threshold. The threshold is on the audience so no other figure can reveal a hidden one by subtraction: a visible `failed_launches` against a hidden `launches` would leak the launch count.

Two cases that look similar and are not:

- A day with **no summary at all** stays `unavailable`, not `suppressed`. Nothing was hidden, because nothing was observed.
- A range **total** is not served by this route; points are per day only, so there is no total that could reveal a withheld day by subtraction. Any future export or card that sums days must sum the suppressed series, never the unsuppressed one.

`403` also covers a blocked publisher DID. Error codes are the same shape as the operator route (`401 unauthorized`, `400 invalid_request`, `403 forbidden`, `405 method_not_allowed`, `503 unavailable`).

### Coverage

Every point carries one of four coverage values. Read it before you read the number.

| Value | Meaning |
| --- | --- |
| `complete` | The day is closed and was finalized from its events. For browser metrics this means "reports received"; nothing can know about browsers that never reported. For runtime metrics it means the day closed, its summaries were finalized, and — when `hub.analytics.runtimeNodes` names the expected runtimes — every one of them reported that day. |
| `partial` | The day is still open. The value is a running count and will change. A closed runtime day is also `partial` when `hub.analytics.runtimeNodes` names expected runtimes and one of them did not report that day: the figure is final, but coverage was incomplete. |
| `unavailable` | No data exists for this day and scope. The value is `null`, never `0`. |
| `suppressed` | Withheld by policy: a publisher-view day under the five-launch minimum. Never produced by the operator route and never by the runtime source. |

A catalog day that was ever flagged as having a gap (a reconciliation reset, a cursor replay) keeps `partial` coverage after it closes. Browser summaries have no gap flag: a closed day is `complete` in the only sense available — every report that arrived was counted. Runtime live metrics are never row-backed; a closed day's value is the last recorded level before midnight, and a day with no recorded level is `unavailable`. A runtime day's coverage is decided once, when it is finalized, and stored on the day row: reading an old day reports what it was, even after the sample-level rows behind it are pruned.

### Error responses

| Status | When |
| --- | --- |
| `401 unauthorized` | No or invalid operator session. |
| `400 invalid_request` | Unknown metric, malformed or reversed range, range too long, browser metric without `game`, or `game` on a catalog metric. |
| `503 unavailable` | The hub is not enabled on this AppView. |

## How browser events arrive

The shell posts to the gateway, which proxies to AppView. Each hop is designed so that a collector problem can never reach the player.

| Route | Caller | Auth | Behaviour |
| --- | --- | --- | --- |
| `POST /v1/play-events` on the **game gateway** | Player's browser | None (same-origin) | 8 KiB body cap, 5 s upstream timeout, always **204**, including when AppView is unreachable or no `APPVIEW_ORIGIN` is configured. Forwards the body to AppView unchanged. The shell embedded `game` and `cid` from the `data-game` / `data-build-cid` attributes the gateway set when it served the page, which are present only on published game routes (and with `data-build-cid` absent when `hub.analytics.browserReporting` is false). |
| `POST /v1/play-events` on **AppView** | Game gateway | None; throttle (600/min, keyed on the caller's address — the gateway's, so effectively installation-wide) | **204 for every non-throttled request**, whatever the body held. Throttled requests also get 204. Body is never logged. |
| `POST /internal/worker/play-events` on **AppView** | Game gateway (worker hop) | Worker bearer token | **204 for every authenticated request**. `401` without a valid token. |

The 204-always rule is deliberate. A `4xx` would invite retries from every open tab, and a dropped report costs nothing. Validation failures are counted in the AppView's log (`analytics: play batch rejected (shape)`, `… dropped (unpublished build)`) and nowhere else.

**Decision: the gateway → AppView hop stays public and throttled.** The worker-authenticated route (`POST /internal/worker/play-events`) exists and works, but switching to it would not change what these counts can be trusted for. The gateway forwards the browser's body **unchanged** (`gateway.dart::_proxyPlayEvents` never parses it), so anyone can hand-craft a valid-shaped batch and have it forwarded with whatever credential the gateway holds. A token would only exclude callers that can reach AppView but not the gateway — and the gateway is the public route. The cost would be a shared secret in the edge component that today holds none.

**Turning browser reporting off.** `hub.analytics.browserReporting: false` (default `true`) stops the shell posting events at all, without touching the runtime collector, the rollups or the stored rows. The switch cannot live on AppView alone: the shell is rendered by the gateway, which is what decides whether the page carries telemetry. The gateway learns the setting from the `GET /v1/moderation` call it already makes before serving a published game: AppView adds `"browserReporting": bool` to that response, and when it is false the gateway omits the `data-build-cid` attribute. The shell starts telemetry only when both `data-game` and `data-build-cid` are present, so nothing is posted — no request is made, rather than made and dropped. `data-game` stays, because the shell also sends it as the OAuth `game` hint. An AppView old enough not to include the field leaves reporting on.

Browser counts are therefore **self-reported**, not authenticated. What the collector does guarantee, and what the decision rests on:

- **Shape** — `decodePlayBatch` accepts only bounded, allowlisted fields, the whole batch or none of it.
- **Publishedness** — `PlayEventIngest.accept` drops every report whose `(game, cid)` is not the directory's current published build.
- **No free-form text** — nothing attacker-supplied is stored as a string.
- **Bounded work** — 8 KiB body, 50 events per batch, 600 requests/min, 24 h raw-event retention.

What it does **not** guarantee is that a report came from a real player. Anyone who knows a published game's URI and its current build CID (both public) can inflate launches, plays and failures, and skew load-time percentiles, for any published game. Those events are summarized into daily rows kept 13 months, so the effect is durable. Treat browser metrics as directional product signals, not as figures for contracts, payouts or anything an attacker would profit from inflating.

**Known defect — the throttle is installation-wide in practice.** AppView keys the 600/min throttle on `resolveClientIp`, and the gateway sends no `X-Forwarded-For`, so AppView sees the gateway's address for every player and all players share one bucket. A spammer can exhaust that bucket and cause real players' reports to be dropped silently. Fixing it needs either the gateway's remote address exposed through `node_host.dart` (which currently hands over only url, method and headers) or the gateway sending a trusted forwarded address, with the gateway's own address added to AppView's `trustedProxies`.

### Event shape

The only shape the collector accepts. There are no free-form fields.

```json
{
  "v": 1,
  "events": [
    {
      "launch": "0123456789abcdef0123456789abcdef",
      "kind": "loaded",
      "game": "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3kzaaaaaaaaaa",
      "cid": "bafyrei…",
      "entryMs": 410,
      "loadMs": 1800
    }
  ]
}
```

| Field | Rule |
| --- | --- |
| `v` | Must be `1`. |
| `events` | 1–50 well-formed events. **A batch is accepted whole or not at all**, so a retry after a partial write can never be half-applied. |
| `launch` | 32 lowercase hex characters, generated by the shell per page load. |
| `kind` | `launch`, `loaded`, `play` or `failed`. |
| `game` | A catalog record URI the directory's own pattern accepts. |
| `cid` | A build CID the publisher's own `validRecordCid` accepts. |
| `entryMs`, `loadMs` | Optional integers in `[0, 60000]`. **Present but invalid rejects the event**; a broken clock is not a missing field. Kept only on the kinds that use them. |
| `failure` | Required on `failed`, refused elsewhere. One of `entry_status`, `entry_fetch`, `shell_setup`. |

## How runtime samples arrive

Each enrolled runtime samples its supervisor every 15 seconds (on aligned UTC boundaries) and posts one batch per boundary to AppView over the authenticated worker channel.

| Route | Caller | Auth | Behaviour |
| --- | --- | --- | --- |
| `POST /internal/worker/runtime-samples` on **AppView** | Enrolled runtime (multiplayer runtime) | Worker bearer token (`WORKER_INTERNAL_TOKENS`) | **200** with `{applied, duplicates, rejected}` for a valid batch; **400** with an error for a malformed batch; **401** without a valid token; with `hub.analytics.runtimeNodes` configured, **403 `not_a_runtime`** for an authenticated node not on the list. The authenticated token's node ID is the sample `source`, so a runtime can never write another source's live state. |

A runtime is trusted and operator-enrolled, so a shape error is a 400 (a deployment bug worth seeing), unlike the browser route's 204-always. A malformed batch is refused whole. A valid batch is applied atomically with its deduplication entry, so a retry after a partial write cannot be half-applied or double-count.

`GET /internal/worker/moderation` (the moderation snapshot the runtime already polls) carries `analyticsDayKeys`, a map of the UTC day to a base64 32-byte daily secret, holding **today** and **yesterday**. A runtime keeps only the two most recent secrets; when the new day's secret arrives it closes the old day under the old secret, then opens the new day. Each secret is kept in memory only. With `hub.analytics.runtimeNodes` configured, the field is present only for a node on the list: a worker that merely reads moderation policy never receives the secret.

### Sample shape

The only shape the collector accepts.

```json
{
  "v": 1,
  "samples": [
    {
      "boot": "0123456789abcdef0123456789abcdef",
      "seq": 1,
      "at": "2026-12-03T12:00:00.000Z",
      "day": "2026-12-03",
      "connected": 2,
      "reserved": 1,
      "capacity": 8,
      "accounts": ["0123456789abcdef0123456789abcdef"],
      "seen": ["abcdef0123456789abcdef0123456789"],
      "worlds": [
        {
          "id": "fedcba9876543210fedcba9876543210",
          "game": "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3kzaaaaaaaaaa",
          "connected": 2,
          "reserved": 1,
          "capacity": 8
        }
      ],
      "used": ["fedcba9876543210fedcba9876543210"],
      "usedGames": {
        "fedcba9876543210fedcba9876543210": "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3kzaaaaaaaaaa"
      },
      "accountGames": {
        "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3kzaaaaaaaaaa": {
          "connected": ["0123456789abcdef0123456789abcdef"],
          "seen": ["abcdef0123456789abcdef0123456789"]
        }
      }
    }
  ]
}
```

| Field | Rule |
| --- | --- |
| `v` | Must be `1`. |
| `samples` | 1–50 well-formed samples, **accepted whole or not at all**. `(source, boot, seq)` is the deduplication key; sequence numbers within one `boot` must strictly increase in a batch. |
| `boot` | 32 lowercase hex characters, a random per-process ID. A restart is a new boot; the AppView keeps one current boot per source. |
| `seq` | Monotonically increasing integer per boot. An older sample from the same boot arriving after a newer one is rejected. |
| `at` | UTC sample time, normally an aligned 15-second boundary. A sample's day must match the day of `at`, except that a sample at exactly UTC midnight may name the day that just closed (the closing snapshot). |
| `day` | The UTC day the keys were derived under. |
| `connected`, `reserved`, `capacity` | Installation-reported totals for this source. Unless `truncated`, they must equal the sum of the listed Worlds; a mismatch is rejected. |
| `accounts` | Pseudonymous account keys connected now (16-byte HMAC, 32 lowercase hex). |
| `seen` | Account keys observed since the previous sample (a join between samples). |
| `worlds` | Per-World `id` (key), optional `game` (catalog URI the World's definition names), `connected`, `reserved`, `capacity`. |
| `used` | World keys observed since the previous sample. |
| `usedGames` | Optional. Map from a World key named in `used` to the catalog URI that World was serving, for the per-game runtime metrics. A key not in `used`, or a value that is not a catalog URI, fails the batch. Absent for a World hosted with no catalog game. |
| `accountGames` | Optional. Map from a catalog game URI to `{connected: [...], seen: [...]}`: the account keys connected in that game now and the keys observed there since the previous sample. Every key must also appear in `accounts` or `seen` respectively, or the batch fails. An account in two games appears in both. Absent when no account was attributed to a game. |
| `truncated` | Optional `true` when a list hit the size cap; the top-level counters may then exceed the listed Worlds. |

A `reserved` seat is a reconnect reservation: it holds a slot but has no open transport, and counts as neither connected nor occupied. An empty `worlds`/`accounts` with zero counters is a **complete empty sample** and zeroes that source's live values.

## Rollup and retention

A single timer inside the hub drives the rollup every five minutes, after the catalog work. Each pass:

1. Rebuilds **today's** per-game summaries from the raw events. Nothing is accumulated between ticks, so a summary cannot drift from the events it describes.
2. Finalizes every day that closed since the last pass, from its events, and marks it `complete`.
3. Finalizes closed runtime days and records today's runtime totals (below).
4. Prunes raw browser events older than 24 hours and daily rows older than 13 months.

The runtime rollup on the same tick records the current installation-wide live totals as a per-minute level, writes today's day-total rows (distinct accounts/Worlds seen, peak slots) as `partial`, finalizes every closed day since the last pass as `complete` (or `partial` if `hub.analytics.runtimeNodes` names expected runtimes and one of them did not report that day), and prunes stale sources and old receipts. A source is stale after 45 seconds without a report.

On a fresh node the first pass seeds its bookmark from the earliest day that has events, so the first day of data is finalized rather than skipped. Days with no events (and days with no runtime sample) finalize to nothing; no zeros are invented. A fresh runtime source that reported an empty sample is a real zero and is written as one.

## Proposed work

None of the following exists in the code. Each is listed with the decision it depends on.

### Configuration

`hub.analytics.enabled`, `hub.analytics.browserReporting` and `hub.analytics.runtimeNodes` are implemented (see [How to enable it](#how-to-enable-it)). Still proposed, per the design reference:

- A runtime list that also *verifies* realtime totals (signed samples or cross-checking), rather than only naming who may report.

### Launcher timing

The shell cannot measure time spent before it opens the gateway. An optional launcher hook with a short-lived correlation ID would let the shell report navigation-to-handoff separately from its own load time. Not planned for the first release.

### Decisions recorded

- **Daily pseudonym keys:** AppView issues each UTC day's secret to enrolled runtimes over the existing authenticated worker channel, in the moderation snapshot response (`analyticsDayKeys`). Rotated at UTC midnight; the previous day is kept for the correction window and discarded after. This was the recommended option (a) — the alternative of a shared installation secret derived locally (b) and of sending raw DIDs to AppView (c) were rejected.
- Browser play is counted at **10 seconds visible**, not on first frame.
- The 60-second unresolved window is a reporting artifact, not a player outcome.
- Browser counts always describe **reports received**. A blocked collector, an offline browser and an ad-blocker all look the same: no report.
- No persistent browser identifier, no cross-installation joins, no IP stored.
- The gateway → AppView hop is **public + throttled, decided**. A worker token would not stop spoofing, because the gateway forwards the player's body unchanged. Browser counts are self-reported; the collector guards shape and publishedness, not honesty. See "How browser events arrive" for what that does and does not buy.
- Runtime live counts drop a source after 45 seconds without a report; a fresh source that reported an empty sample is a real zero.
- **The publisher view serves the browser metrics and all six per-game runtime metrics**, completed days only, and suppresses days under five of the relevant audience — launches for browser metrics, distinct accounts (`active_accounts`) for runtime. The threshold is on the audience for every metric on that day, so no other figure reveals a hidden one by subtraction. A day with no summary stays `unavailable`, not `suppressed`. Per-game account attribution rides in the sample's `accountGames` lists; an account in two games counts once for each.
- **Per-game runtime attribution comes from the `game` the runtime reports on each World**, so it is self-reported: a World hosted with no catalog game counts installation-wide and for no game. World keys are installation-wide derived, so two hosts of the same World share a key; the day sets dedupe that, but per-game boundary sums add across hosts (a long-standing gap the design doc flags as needing a host lease).
