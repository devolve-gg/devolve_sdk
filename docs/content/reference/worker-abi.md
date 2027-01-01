---
title: Wasm worker ABI
description: Zero-import WebAssembly guest ABI, trusted server time, 8-byte-aligned event batches, 48-byte DevolveStepHeader, scheduled wakes, and ATProto authority persistence.
---

The Wasm worker's `on_step(tick, now_ms, events_ptr, events_len)` export receives an 8-byte-aligned batch of player events with microsecond ages. The runtime calls it on demand (`tickHz: 0`) or on a fixed tick rate (`1..60 Hz`). Your worker returns a 48-byte step header to send binary WebSocket frames, kick slots, schedule turn timers, or save state. You control the wire format and state layout.

For a walkthrough and starter code, see [Custom WebAssembly](/docs/custom-wasm/).

Compile a zero-import `wasm32` module and [declare it in `devolve.json`](/docs/custom-wasm/#enabling-a-webassembly-worker) with `abi: 1` (or `abi: 2` if your worker makes outbound HTTP calls). You can list up to seven extra `.wasm` files in `worker.modules`. Use `config.blob` to select a module by its published blob CID. Every module uses the same `worker.world` caller policy, capacity ceiling, and tick rate. See [Stateless vs. stateful workers](/docs/publisher-cli/#stateless-vs-stateful-workers) for when to use `worker.operations` vs. `worker.world`.

---

## 1. Exports & Zero-Import Sandbox

Every Wasm module must have **zero host/WASI imports** and export:

| Exported symbol | Signature | Required? | Purpose |
| --- | --- | --- | --- |
| `memory` | Linear memory (`0..128` pages, up to `8 MiB`) | **Yes** | Little-endian guest RAM |
| `alloc` | `(size: i32) -> i32` | **Yes** | Returns a positive scratch offset aligned to **8 bytes** for incoming event/init/restore buffers. Skipped (pointer `0`) when payload length is `0`. |
| `on_step` | `(tick: i32, now_ms: i64, events_ptr: i32, events_len: i32) -> i32` | **Yes** | Processes the packed event batch and returns an 8-byte-aligned `*DevolveStepHeader`, or `0`. Live steps start at `tick = 1` (`tick = 0` for stateless rules). |
| `on_init` | `(ptr: i32, len: i32) -> ()` | Optional | Called once on instance open (before `on_restore`) when the world record defines `config.init` (`≤ 16 KiB`; receives decoded bytes if `config.init` is `{"$bytes": "<base64>"}`, otherwise UTF-8 JSON bytes). |
| `on_restore` | `(ptr: i32, len: i32) -> ()` | Optional | Called once on cold wake (after `on_init`, before seating players) when a saved private checkpoint exists in `authority.db` (receives raw checkpoint bytes or UTF-8 JSON bytes). |
| `on_close` | `(now_ms: i64) -> i32` | Optional | Called once on orderly world teardown. Return `*DevolveStepHeader` (persistence fields only) to flush final records or checkpoint bytes, or `0`. |

### Trusted server time (`now_ms` and `age_us`)

Because guest modules have zero WASI imports, the runtime supplies trusted host time directly:

- **`now_ms` (`i64`):** Unix epoch milliseconds from `multiplayer_runtime`, clamped monotonically within each live world instance so wall-clock step-backs never move time backward. Passed to both `on_step` and `on_close`.
- **`age_us` (`u32` per event):** Elapsed microseconds (measured on a monotonic clock) between when the runtime queued that event and when it built the step batch, saturating at `0xffffffff` (~71.6 minutes).
  - Sub-tick delta in seconds: `age_us * 1e-6`
  - Approximate Unix receipt timestamp in ms: `now_ms - (age_us / 1000)`

### Packed 8-byte-aligned event batch (`events_ptr .. events_ptr + events_len`)

Events are packed in strict chronological arrival order across all players and lifecycle events. The runtime retains at most **2** queued `INPUT` events per slot (latest-2-wins). If an event would push the batch past the `16 KiB` step batch cap, it and any later events remain queued for the next step.

Because `alloc` returns an 8-byte-aligned base and each `WasmEventHeader` is 8 bytes (`stride = (8 + payload_len + 7) & ~7`), every event payload sits on an **8-byte boundary** in guest memory:

```text
Offset  Size  Type     Description
0       1     u8       tag:
                         1 = JOIN       (player seated at slot; payload = UTF-8 verified DID)
                         2 = LEAVE      (player left, kicked, or 15s resumeGrace expired; empty)
                         3 = INPUT      (raw client payload bytes)
                         4 = RECONNECT  (player re-attached to reserved slot within grace; empty)
                         5 = HTTP_RESULT (host completion, slot 0, UTF-8 JSON)
1       1     u8       slot: 1..64 for players, 0 for HTTP_RESULT and stateless rules eval
2       2     u16_le   payload_len (0 for LEAVE/RECONNECT)
4       4     u32_le   age_us (microseconds buffered before this step)
8       N     u8[N]    payload bytes (8-byte aligned)
8 + N   0..7  u8[]     zero-padding to 8-byte stride
```

Live `INPUT` payloads are capped at **`1 KiB`** in ticking worlds (`tickHz > 0`) and **`8 KiB`** in event-driven worlds (`tickHz == 0`).

### Player slots and verified DIDs

Clients never see `slot` on the wire. Internally, `slot` (`1..64`) is a compact connection handle that avoids repeating 32-byte DID strings on every `60 Hz` input and lets Wasm address recipients with a single `u64` bitmask.

Because Wasm linear memory persists across `on_step` calls while the world is awake, maintain a 64-entry `slot_to_did` table indexed by `slot - 1`:

```rust
// Handle host events before indexing the persistent player table.
if header.tag == TAG_HTTP_RESULT {
    world.handle_http_result(payload);
    return; // Done with this event. Continue processing the batch.
}
let idx = (header.slot - 1) as usize;
match header.tag {
    TAG_JOIN => {
        // Copy out of the scratch event buffer:
        let did = core::str::from_utf8(payload).unwrap();
        world.slot_to_did[idx] = Some(did.to_string());
    }
    TAG_INPUT => {
        let player_did = world.slot_to_did[idx].as_deref().unwrap();
        world.apply_input(player_did, header.slot, header.age_us, payload);
    }
    TAG_RECONNECT => {
        // Player kept the same slot and DID; unicast current state if needed.
    }
    TAG_LEAVE => {
        // Runtime already cleared any un-stepped INPUTs for this slot.
        // A later JOIN in the same batch may assign this slot to a new player.
        world.slot_to_did[idx] = None;
    }
    _ => {}
}
```

**Across cold sleep and wake (`on_restore`):** Always key durable player state (like chess color, inventory, or score) by **DID**, never by `slot`. When an idle World wakes up, `on_restore` runs before any players connect. Start with an empty `slot_to_did` table and re-bind players as fresh `JOIN` events arrive, since returning players can receive a different `slot` number.

**Stateless rules evaluation (`--deterministic`):** The host calls `on_step` at `tick = 0` with one `INPUT` event at `slot = 0`, `age_us = 0`, and UTF-8 JSON payload bytes. `now_ms` defaults to the host's Unix epoch milliseconds, or `--now-ms` in local previews. Return the UTF-8 JSON result via `SEND`, or `0` for `null`.

### 48-Byte `DevolveStepHeader` (`#[repr(C, align(8))]`, Little-Endian)

```c
// 48 bytes, align(8) — identical layout across Rust, C/C++, Zig, TinyGo on wasm32
typedef struct {
  uint32_t flags;         // Offset 0:  bitmask (see below)
  uint32_t reserved;      // Offset 4:  must be 0
  uint32_t out_ptr;       // Offset 8:  outbound message or SEND_BATCH buffer pointer
  uint32_t out_len;       // Offset 12: total output bytes (0..65536)
  uint32_t records_ptr;   // Offset 16: ATProto records JSON or raw checkpoint bytes pointer
  uint32_t records_len;   // Offset 20: 0..65536
  uint64_t targets_mask;  // Offset 24: SEND recipients, bit (slot - 1) == 1 (UINT64_MAX = broadcast)
  uint64_t kick_mask;     // Offset 32: bit (slot - 1) == 1 evicts slot & closes socket with 1008
  uint64_t wake_at_ms;    // Offset 40: scheduled wake deadline in Unix epoch ms when WAKE (0x10) is set
} DevolveStepHeader;      // Total: 48 bytes
```

**`flags` bitmask** (the host rejects unknown bits or conflicting combinations):
- `0x00` (`NONE`): Nothing to send, persist, or reschedule. `kick_mask` can still evict slots.
- `0x01` (`SEND`): Sends `out_ptr..+out_len` as a raw WebSocket binary frame (`opcode 0x02`) to every connected slot whose `1 << (slot - 1)` bit is set in `targets_mask`.
- `0x02` (`SEND_BATCH`): Sends up to `64` separate binary frames packed in `out_ptr..+out_len` (`≤ 64 KiB` total), useful for private per-player views like card hands or fog of war. Each envelope starts on an 8-byte boundary (`stride = (16 + payload_len + 7) & ~7`):
  `[u64_le targets_mask, u32_le payload_len, u32_le reserved = 0, u8[payload_len] payload, pad_to_8]`.
  Mutually exclusive with `SEND`. In ticking worlds, each emitted frame is capped at `16 KiB`.
- `0x04` (`WRITE_RECORDS`): `records_ptr..+records_len` holds a UTF-8 JSON array of `1..8` ATProto authority record writes. Mutually exclusive with `CHECKPOINT_BYTES`.
- `0x08` (`CHECKPOINT_BYTES`): `records_ptr..+records_len` holds raw binary checkpoint bytes (`≤ 64 KiB`) stored privately in `authority.db` and passed back to `on_restore`. Mutually exclusive with `WRITE_RECORDS`.
- `0x10` (`WAKE`): Arms or cancels a host deadline timer in event-driven worlds (`tickHz == 0`). When `wake_at_ms > 0`, the runtime schedules `on_step(tick, now_ms, 0, 0)` at `wake_at_ms` Unix epoch milliseconds, replacing any previous timer and chaining waits longer than 1 hour automatically. Setting `wake_at_ms == 0` cancels the active timer. Steps that omit `WAKE` leave any active timer untouched and must set `wake_at_ms = 0`.
- `0x20` (`HTTP_REQUEST`): Submits one outbound HTTPS request from the output buffer. Mutually exclusive with `SEND` and `SEND_BATCH`.

Set `out_len = 0` when no output flag is set, `records_len = 0` when neither persistence flag is set, and `wake_at_ms = 0` when `WAKE` is not set.

### Calling an external HTTP service

To let a worker call an external HTTPS endpoint, set `"abi": 2` in your `devolve.json` worker block and add an `http` array. Each rule authorizes one module path, HTTP method, and exact HTTPS URL (including any fixed query string):

```json
{
  "module": "workers/chat.wasm",
  "method": "POST",
  "url": "https://api.deepl.com/v2/translate",
  "responsePath": "/translations/0/text",
  "auth": {"header": "Authorization", "scheme": "DeepL-Auth-Key", "secret": "deepl"}
}
```

Omit `auth` for public endpoints. Supported auth headers are `Authorization`, `X-API-Key`, and `Api-Key`, and you can omit `scheme` for a raw key. Published manifests are public, so never put secrets in URLs, game files, World records, or logs.

#### Approving and managing secrets

After publishing your build, register the secret with the CLI:

```sh
devolve secret set deepl --game <game-id> --daily-limit 100
```

Check the printed operator, publisher, game, caller list, module CIDs, destinations, and allowed response fields before entering the key. The CLI hides your input and opens PDS OAuth to confirm. Run `devolve secret list --game <game-id>` to inspect active approvals, or `devolve secret remove deepl --game <game-id>` to revoke one. Revoking a secret stops future calls, though it can't undo requests already sent to the provider.

**Re-run `devolve secret set` whenever you change the module bytes, module path, room policy, method, URL, response path, or auth binding.** Removing a rule from the live build blocks future calls even from open rooms, and `secret remove` prevents a rollback from restoring access.

#### Security and response filtering

- **Grant checks:** The Wasm host locks allowed methods and URLs when it opens a verified module. On every call, the authority service checks the worker's game assignment, current listing, pinned build, and matching secret approval. Only published room instances get grants.
- **Play tickets:** HTTP-enabled modules require signed play tickets matching `room.callers`, and the runtime enforces the published tick rate and capacity cap. Treat world init data, player inputs, and restored state as untrusted. Approval covers the whole module, which can call endpoints on timers, choose request bodies, spend quota, and forward results to players or public records.
- **Response filtering (`responsePath`):** Credentialed responses return only the HTTP status by default. To pass back one JSON string, number, or boolean from a `2xx` response, set `responsePath` using up to eight slash-separated field names or zero-based array indices (ASCII letters, digits, underscores, and hyphens only). In the example above, the worker receives the first translation string as JSON bytes. Missing fields, nulls, arrays, objects, and malformed replies fail closed. Public endpoints return full response bytes.
- **Key hygiene:** Use a separate low-privilege key and set a spending cap at the provider, since single API calls can have variable costs. The authority injects the key outside Wasm and strips headers, credentialed error bodies, and direct key echoes, but avoid diagnostic endpoints or APIs that can transform and echo keys or mint new credentials.

#### Request format and rate limits

Return `HTTP_REQUEST` from `on_step` with UTF-8 JSON in `out_ptr..+out_len`. Rust workers can include `packages/devolve_wasm_abi/http.rs` and call `http::get(id, url)`, `http::post(id, url, json_body)`, or `http::put(id, url, json_body)` to build the buffer (keep the buffer alive until after `on_step` returns):

```json
{"id":7,"method":"POST","url":"https://api.deepl.com/v2/translate","body":"{\"text\":[\"Hello\"],\"target_lang\":\"DE\"}"}
```

Use a unique unsigned 32-bit `id` for each in-flight request. A later step receives `HTTP_RESULT` at slot `0` with either `{"id":7,"status":200,"body":"<base64 response bytes>"}` or `{"id":7,"error":"request_failed"}`. After base64 decoding a `responsePath` result, parse that JSON value once.

- **Disallowed calls & redirects:** The host rejects disallowed methods or URLs as an invalid step before dispatch. Redirects are disabled, and credentialed non-`2xx` replies return only the status and an empty body.
- **Per-world & per-game limits:** Each World allows up to `2` in-flight calls (returning `busy` when full) and `60` attempts per UTC minute (returning `rate_limited`, counting `busy` results). The authority also caps all Worlds of a game combined at `60` attempts per UTC minute (including denied grants, which return `request_failed`).
- **Daily secret quota:** The authority counts attempts per game and secret name across all rooms and destinations. The default daily limit is `1,000` (configurable from `1` to `86,400`), resetting at midnight UTC. Failures and timeouts count, and rotating or removing a secret doesn't reset the counter.
- **Timeouts & sizes:** Both the live grant check and the external request have a `5`-second timeout. Request and response bodies are capped at `8 KiB` each. The host doesn't retry failed calls, and closing a World discards pending requests.

---

## 2. WebSocket Wire Frames (Client ⇄ World)

The runtime delivers each client message as an `INPUT (3)` event on
the sender's slot. The payload starts at byte zero. Each message emitted
by `SEND` or `SEND_BATCH` becomes one binary frame per targeted client.

Each frame carries raw game payload bytes starting at offset zero (up to `64 KiB` inbound per frame). The [managed Relay service](/docs/relay/)
defines its own framing inside these binary payloads.

---

<a id="3-unified-atproto-authority-records"></a>
## 3. Private Checkpoints & Public Authority Records

Every World of a published game runs under that game's isolated **authority scope** (`scope = g/<publisherDid>/<gameKey>`), whether the World was created by the publisher or by a player. The authority identity has zero access to publisher or player repositories.

On the first join to a published Wasm World, the runtime verifies the release module and asks the authority service to set up the game's authority account. Later Worlds reuse that same account. If provisioning is temporarily unavailable, the join returns HTTP `503` (`authority_unavailable`) and can be retried.

Sleep/wake checkpoints are stored privately in `authority.db` rather than published to the AT Protocol firehose, so hidden state like shuffled decks stays secret. If no checkpoint exists yet, the World starts fresh. If the checkpoint store can't be reached, the runtime returns HTTP `503` before letting players join so saved progress is never overwritten.

For public AT Protocol records like official match results or player stats, set `WRITE_RECORDS (0x04)` and place a UTF-8 JSON array of `1..8` write descriptors at `records_ptr..+records_len`:

1. **Private JSON checkpoint (omitting `collection`):**
   Omit `collection` to store a private JSON checkpoint in `authority.db` as an alternative to binary `CHECKPOINT_BYTES`. It's passed back as UTF-8 JSON bytes to `on_restore` on the next cold wake:
   ```json
   [
     {
       "value": { "fen": "rnbqkbnr/pppppppp/8/8/4P3/8/PPPP1PPP/RNBQKBNR b KQkq - 0 1" }
     }
   ]
   ```
2. **One public record per match or event (append-only):**
   Specify your game's custom `collection`, omit `rkey`, and include a distinct field like `matchId` or `now_ms` in `value`. The runtime derives `rkey = fingerprint([scope, worldKey, collection, value])`, scoped to `worldKey` so two Worlds never collide, and fills in `$type`, `world`, and `writtenAt` if omitted:
   ```json
   [
     {
       "collection": "com.studiogame.match",
       "value": {
         "matchId": "match-42",
         "winner": "did:plc:abcdefghijklmnopqrstuvwx",
         "moves": 34
       }
     }
   ]
   ```
3. **One canonical public record per player across all Worlds of your game (upsert):**
   Look up the player's verified DID from `slot_to_did` and pass it as `rkey` (ATProto record keys allow `[A-Za-z0-9._:~-]`, so `did:plc:...` works directly). Because all Worlds of your game share the same Game Authority repository, this creates or updates that player's canonical record across every World:
   ```json
   [
     {
       "collection": "com.studiogame.playerStats",
       "rkey": "did:plc:abcdefghijklmnopqrstuvwx",
       "value": { "rating": 1540 }
     }
   ]
   ```

| Target | Storage / Collection & `rkey` | Size cap | Rate limit / coalescing |
| --- | --- | --- | --- |
| **Private checkpoint** | Private `world_checkpoints` row in `authority.db` keyed by `(scope, worldKey)` | `64 KiB` raw bytes | Trailing-edge coalesced to at most `1 write / 5s` per world; dirty buffered state flushes on orderly teardown. |
| **Custom authority records** | Approved NSID on `game.authorityDid`'s PDS (excludes `com.atproto.*`, `app.bsky.*`, `gg.devolve.*`), explicit `^[A-Za-z0-9._:~-]{1,128}$` or derived fingerprint | `16 KiB` per serialized record (`1..8` descriptors/step) | `30 writes/hr` per world and `200 writes/hr` per game scope. Multi-record steps commit together via `com.atproto.repo.applyWrites`. |

Inline/unpinned local-development modules (`config.module`) run with authority persistence disabled (`scope = null`).

---

## 4. Local Validation & Hard Resource Limits

Build the Rust Wasmtime host and validate or preview your module locally with `worker_tool.dart` (pass `--deterministic` for the optional float-free deterministic validation tier):

```sh
cargo build --locked --manifest-path apps/multiplayer_runtime/wasm_host/Cargo.toml
cd apps/multiplayer_runtime
dart pub get
export WORKER_WASM_HOST="$PWD/wasm_host/target/debug/devolve-wasm-host"
dart run bin/worker_tool.dart validate path/to/your_worker.wasm
dart run bin/worker_tool.dart preview --deterministic --actor did:plc:example \
  --now-ms 1796814000123 \
  --input '{"kind":"create","payload":{"maxEntries":10}}' \
  path/to/your_worker.wasm create
```

- **Module & memory caps:** `≤ 512 KiB` `.wasm` binary (note: control frames over the JSON/base64 host pipe cap at `600,000` bytes, fitting raw modules up to `~439 KiB`), `≤ 8 MiB` linear memory (`128` pages), `≤ 16 KiB` packed event batch per step.
- **CPU fuel:** **`1,000,000` Wasmtime fuel** per world `on_step` / `on_restore` / `on_close` (`WasmRequirements::Standard`); **`2,000,000` fuel** per stateless evaluation (`WasmRequirements::Deterministic`, floating-point instructions disallowed).
- **World & network ceilings:** `tickHz: 0..60`, `capacity: 1..64` players, max `2` queued inputs/player/step (latest-2-wins), Multiplayer Runtime defaults of `30 msgs/s` and `8 KiB/s` inbound per socket, a `2 MiB/s` per-socket slow-consumer cap (`1001`), and `≤ 256 KiB/s` of Wasm output and `≤ 512 KiB/s` of total fan-out per World (`out_len × targetedConnectedPeers`).
- **Multi-core pooling:** `WasmHostPool` distributes active worlds across `WORKER_WASM_PROCS` (`1..8` by default, matching CPU cores) isolated `devolve-wasm-host` child processes.

---

## Maintaining the ABI

The guest ABI constants, struct codecs, export signatures, and host pipe frame layouts are generated by `tool/generate_wasm_abi.dart`. Run `dart tool/generate_wasm_abi.dart` from the repository root after changing any ABI definition. CI runs `dart tool/generate_wasm_abi.dart --check`, verifies Dart and Rust codecs against shared golden byte vectors, and tests freshly compiled stock workers.
