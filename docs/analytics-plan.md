# Analytics reference

**Draft, December 2026.** [Open the dashboard](analytics-preview.html). The preview uses sample data and collects no events.

## How the counts work

One publisher has two games. Three public Worlds are active. Two players and a spectator share one World. The other two Worlds are empty.

| Published games | Publishers | Active public Worlds | Occupied Worlds | Connected accounts |
| --- | --- | --- | --- | --- |
| 2 | 1 | 3 | 1 | 3 |

The spectator takes a slot and counts as a connected account. A browser play requires 10 seconds of visible game time, even for a single-player game.

## Dashboard views

| View | Operator | Publisher |
| --- | --- | --- |
| Games | The installation and its six most played games | Games owned by this publisher |
| Default trend | Daily active accounts | Daily plays |
| Live status | Connected accounts, occupied Worlds, slot capacity and reporting delays | No live data |
| Launches | Plays and frame load p95 | Attempts, loaded frames, failed and unresolved launches, and the share that reached 10 seconds |
| Game selection | Opens account history | Opens play history and launch figures |

Select a row to see 7 or 28 days of history. Choose a metric from the chart title. Hover, tap or use the arrow keys to inspect a day. Gaps mark incomplete reports. The table shows the last completed UTC day. Runtime counts stay current.

AppView tracks the catalog, the browser reports launches and participating runtimes report connections. Coverage depends on which repositories the installation indexes and which browsers and servers report. Include sample sizes with rates and percentiles. Compare complete periods of equal length. A release marker shows when a build changed.

## Metric definitions

### Catalog

| Label | Definition |
| --- | --- |
| Published games | Distinct current catalog AT URIs accepted by this AppView, excluding tombstones and blocked games or publishers. Include external listings and soft-hidden games. Show **Listed games** separately for the public feed subset. |
| Publishers | Distinct repository DIDs of those catalog records. A linked build PDS, game authority or World owner does not become a publisher by hosting data. |
| New games / new publishers | First observation of an eligible catalog URI / publisher DID since measurement began. Keep the first-seen key across removal and restoration. Label imports separately. |
| Releases | A change in the validated build reference (URI and CID) on a catalog record. Count initial releases separately. Renames, new icons and metadata edits do not count. Record rollbacks as changes. External games without build references have no release series. |

Use the full catalog URI as the game key throughout. Handles, display names, slugs, storage accounts and build CIDs can change or be shared. **Published** describes catalog presence. To measure what this operator actually serves, filter by hosted versus external listing and show observed gateway coverage. Do not infer successful play from publication.

### Worlds and players

| Label | Definition |
| --- | --- |
| Active public Worlds | Public definitions for eligible games that currently allow play, including full and dormant Worlds. Apply the directory's visibility, moderation and expiry rules. Report as **indexed**. |
| Occupied Worlds now | Distinct World addresses with at least one connected peer in the latest complete runtime sample. A running empty simulation and a reserved reconnect slot both count as zero. |
| Worlds used per day | Distinct World addresses with any observed connected interval during the UTC day, including short visits. Count a World once across restarts. |
| Connected accounts now | Distinct verified DIDs currently connected across reporting runtimes. One account in two Worlds counts once for the installation. |
| Daily active accounts | Distinct verified DIDs with a successful realtime connection at any time that day, including authenticated guests. Include existing connections at midnight. Exclude failed joins, issued tickets and login alone. |
| Connected slots / peak | Number of open peer connections / highest simultaneous installation-wide sample in a period. A spectator occupies a slot. Report disconnected reservations separately. Never sum individual hosts' peaks. |

A **World** is identified by the owner's DID and record key. Attribute it to the definition's validated game URI. A publisher need not own any of the Worlds used by their game. For simultaneous reports of the same World, use a single authoritative host lease. Flag conflicting owners of the lease and suppress affected totals until reconciled.

**Active players** is a useful question with two different answers. A verified account may be a guest, a spectator or one of several accounts used by the same person. The platform cannot tell who actually played a turn. Show **active accounts** for observed realtime participation and **plays** for browser activity. Do not add these series. A future optional game-defined event can measure a move or a completed round separately.

Compute unique counts independently per game, publisher portfolio and installation. Alice visiting two games from one publisher contributes one portfolio account and one account to each game. Daily uniques cannot be summed to get weekly or monthly uniques. Start with a daily trend. Longer-window uniques require a separate decision about longer-lived identifiers.

### Browser play and loading speed

Instrument the platform shell in [player.dart](../apps/game_cdn/web/player.dart) once, with no game SDK change. This works when cached HTML and assets bypass the origin. Count only published catalog launches. Exclude previews, replay, direct build or asset routes, and internal page navigation. External launches are unobserved unless the publisher opts into a separate reporting integration.

| Metric | Trigger |
| --- | --- |
| Launch attempt | First visible mount of the published shell. Generate a random in-memory launch ID per top-level load. Reload starts a new attempt. |
| Frame loaded | First load of the intended game document after assigning `srcdoc`. Ignore the initial blank frame. A frame can load even if the game later fails. |
| Play | The loaded frame has accumulated 10 seconds with the page visible. Count once per launch. This is an engagement estimate, including signed-out and single-player use. |
| Entry failures | Explicit entry fetch or shell setup failures divided by reported attempts. Report attempts without a terminal signal after 60 seconds separately as unresolved. |
| Load time | p50 and p95 of shell navigation start to frame load. Track entry fetch duration separately. An optional validated frame message can report **game ready**. Show its coverage. |

The shell cannot measure time spent on a site before it opens the gateway. For a slow play link, add an optional launcher timing hook for navigation to shell handoff with a short-lived correlation ID passed in memory. Keep launcher, shell, entry and game-ready timings separate. Count no launcher-only event as a play. Never infer launches from file requests, cache misses or ticket issuance.

## Data collection

Start with an optional AppView module and a separate **analytics.db**. Each installation controls which sources report. Use a background writer and bounded queues. No new AT Protocol collections, game manifest fields or Wasm changes are required for the baseline. Keep analytics out of the game startup, join and simulation critical paths.

1. **Directory.** Reuse [GameDirectory](../apps/appview/lib/src/hub/directory.dart). Snapshot eligible games, publishers and public Worlds every five minutes and at UTC day boundaries. Capture accepted catalog transitions in a small transactional outbox next to directory writes, then drain by sequence. Make replay idempotent. Reconcile against snapshots. Bootstrap existing records as a baseline, with no fabricated publication dates. `indexed_at` changes on updates. The current `hub_sessions` index excludes closed records and clamps expiry, so it cannot establish total Worlds ever created. Map today's open/full and unexpired records to eligible. When the lifecycle changes, use active with no past deadline. Preserve the counting rule across that migration.
2. **Runtime.** Observe actual peer attach, resume, detach and shutdown in [WorldHub](../packages/devolve_realtime/lib/src/client/world_hub.dart). Sample [WorldSupervisor](../packages/devolve_realtime/lib/src/world_supervisor.dart) on aligned 15-second boundaries. Its current `metrics().peers` includes reservations. Use `connectedPeerCount` for occupancy. Carry first-seen account and World observations between samples so a two-second visit is counted. Include still-connected peers in each new UTC day. Count fresh joins and reconnects separately. Send complete snapshots, including explicit empty ones, over an authenticated internal channel.
3. **Browser.** Supply the canonical game URI and build CID from the verified release in [gateway.dart](../apps/game_cdn/lib/src/gateway.dart). Add a same-origin, uncached, write-only POST endpoint. Batch tiny allowlisted events asynchronously with credentials omitted and referrer suppressed. Validate shape, known game/build association, timestamp, sizes and event sequence. Rate-limit and bound IDs. Browser reports remain estimates even after filtering. Disable request body and URL logging for ingestion. A blocked collector must never prevent play.
4. **Other hosts.** Only include operator-enrolled, authenticated runtimes in verified totals. Allow publisher-hosted or player-hosted summaries later as a separate **self-reported** series with provenance. Show unsupported or missing coverage as unavailable. Never ask a game to relay another player's identity to analytics.

### Data contract and storage

| Proposed input | Fields and behavior |
| --- | --- |
| Internal runtime batch | Authenticated source, boot ID, monotonic sequence, UTC sample time, game URI, opaque World key, connected and reserved counts, capacity, pseudonymous connected account keys, interval participants and bounded counters by outcome. Empty snapshot clears live values. |
| Public shell event | Schema version, launch ID, game URI, build CID, event kind and optional bounded duration in milliseconds or failure category. Use receipt time for attempt date and join later stages by launch ID. No free-form fields. |
| Directory transition | Local outbox ID, observed UTC time, catalog URI, publisher DID, old/new eligibility, old/new build reference and transition type. Keep publication and moderation changes separate. |

- **Ingest.** Unique runtime key `(source, boot, sequence)` and shell key `(launch, stage)`. Apply a batch and its deduplication entry atomically. Retries cannot increment totals twice. Old batches can repair history within 10 minutes but cannot replace newer live samples. Maintain one current boot per enrolled runtime. Reject implausible clock skew. Partition large snapshots with a part count and apply only complete sets.
- **Live.** Keep the latest snapshots in memory. After 45 seconds without a report mark a source stale and remove its values from live counts. Show the observed subtotal, reporting fraction and partial status. Missing all sources means unknown. A complete empty snapshot means zero. Detect sequence gaps and expose dropped reports.
- **Daily sets.** Derive opaque account and World keys at trusted runtimes using installation-wide random daily secrets and domain-separated HMAC inputs. All enrolled runtimes use the same key for a given day. Deduplicate within each scope in private temporary sets. A midnight batch splits observations by day. Discard the keys and sets after the correction window. Never send raw player DIDs or World addresses into analytics. Pseudonyms remain sensitive.
- **Rollups.** Store live samples per minute (last and peak), daily aggregates by scope and metric, launch histograms by game/build and daily coverage. Record numerator, denominator and histogram buckets to recompute combined rates and percentiles. Retain aggregate-only minute data for 48 hours and daily data for 13 months. Keep launch deduplication and runtime receipt keys at most 24 hours. Exclude ephemeral identifiers from backups. These are proposed defaults.
- **Cost control.** A runtime generates 5,760 samples per day. At 1,000 concurrent accounts, 16 raw bytes per opaque account key alone cost about 92 MB/day before framing. Start with compact batches and measure traffic, writer latency and queue depth. Add delta batches and periodic full reconciliation if needed. On overload drop analytics first and mark gaps. Do not bill publishers from this data.

### Aggregate query

The first version can expose the same aggregate query through the AppView, CLI and future portal. One example for a publisher's combined catalog follows. The authenticated session supplies the publisher scope. The end date is exclusive.

```http
GET /v1/publisher/analytics?metric=active_accounts&bucket=day&from=2026-12-02&to=2026-12-04
```

```json
{
  "scope": "my_catalog",
  "metric": "active_accounts",
  "unit": "distinct_accounts",
  "source": "managed_realtime",
  "asOf": "2026-12-04T00:10:00Z",
  "points": [
    {"start": "2026-12-02T00:00:00Z", "value": 528, "coverage": "complete"},
    {"start": "2026-12-03T00:00:00Z", "value": null, "coverage": "partial"}
  ]
}
```

Define shared Dart and generated TypeScript enums for metric, bucket, source and coverage. Use `complete`, `partial`, `unavailable` and `suppressed`. Complete means the expected reporters checked in for the bucket. Browser counts always describe the reports received, since blocked or offline browsers are invisible.

### Access and privacy

Expose read-only, authenticated AppView endpoints. Suggested routes are `GET /v1/operator/analytics` and `GET /v1/publisher/analytics`. Accept bounded UTC dates, metric enums, optional game URI and granularity. Return scope, units, bucket boundaries, as-of time, coverage by source and a value or explicit reason for missing data. Return private, non-cacheable responses. Reuse the same queries for the operator CLI and dashboard.

- Require an existing [operator session](../apps/appview/lib/src/operator_sessions.dart) for installation aggregates. Give publishers a dedicated read-only dashboard session after verified sign-in. Derive their DID server-side and validate ownership against the catalog URI on every request. A player session held by game code, linked storage account, World owner or arbitrary DID parameter grants no analytics access.
- Do not expose player IDs, World IDs, invite data, IPs, chat, gameplay content, full URLs, query strings, fragments or raw events. Keep public discovery separate. [GamesHub](../apps/appview/lib/src/hub/hub_api.dart) already accepts `playingNowByGame`, but [AppView startup](../apps/appview/lib/devolve_node.dart) leaves it unset. Its default zero is no evidence of inactivity. Leave public counts unchanged pending a separate visibility decision.
- Show publishers only completed UTC days for engagement. Suppress small audiences (proposed minimum five distinct accounts for realtime metrics or five launches for browser metrics). Apply suppression across cards, API, exports and totals that would reveal hidden cells by subtraction. No splits by private World, visibility or individual. Avoid arbitrary overlapping filters. Show a coverage note instead of a false zero. Keep detailed live operations restricted to operators.
- Make collection configurable per installation, disclose observed signals and retention, and support disabling browser reporting. Avoid persistent browser IDs and cross-installation joins. Separate product analytics from diagnostic logs.

## Rollout checks

1. **Catalog first.** Add snapshot queries, baseline, daily trends and the operator CLI. Verify a rename, linked storage migration, duplicate commit, takedown, restoration and soft hide. Confirm operator totals agree with the eligible directory set.
2. **Runtime next.** Verify two accounts, one spectator, one account in two Worlds, a reconnect reservation, a short join, a midnight connection, a stale host and a restarted host. Check that occupancy can reach zero while definitions remain active.
3. **Browser and publisher view.** Test a cached single-player launch, a background tab, failed fetch, direct preview, duplicate stages and a launch spanning midnight. Compare timings with a browser trace. Verify cross-publisher requests fail and suppressed figures cannot be reconstructed from totals.
4. **Before enabling.** Simulate a full analytics queue and an unavailable collector. Confirm publishing, loading and joins continue normally. Inspect stored rows and logs for identifiers and invitation data. Confirm no prior days were invented.

**Decisions to review:** whether small publishers should see exact daily counts for their own games, whether third-party reporting belongs in the first release, and whether longer-lived identifiers are justified for retention analytics. The suggested first release uses suppression, operator-managed sources and daily identities only.
