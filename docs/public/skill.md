---
name: devolve
description: Build, validate, preview, and publish multiplayer browser games and Design Mode assets on Devolve (AT Protocol).
---

# Devolve Agent Skill

Use this guide when building or publishing a browser game for **Devolve** (`https://devolve.gg`), or when adding Design Mode / multiplayer to an existing game.

Use the [documentation index](/llms.txt) to find a guide or read the [complete SDK reference](/llms-full.txt).

---

## 1. Games and worlds

| Noun | ATProto Record | Where it lives | Role |
| --- | --- | --- | --- |
| **Game** | `gg.devolve.game.build` + `gg.devolve.game.catalog` | Publisher's PDS or linked PDS storage for large builds | Immutable release + store listing served on `cdn.devolve.gg` |
| **World** | `at://<hostDid>/gg.devolve.world/<rkey>` | World owner's PDS | Identifies a world, links to the game's catalog, stores optional owner `config` (map, rules, initial physics), and can advertise the full WebSocket join URL in `endpoint`. |

On cold wake, Devolve's `RealtimeServer` resolves `/play/<hostDid>/<rkey>`
to the exact world record. The publisher hosts a game-wide world by writing
under the publisher DID. Players can write their own worlds and make them
public, restrict admission to specific DIDs with `allowedDids`, or gate entry
with `inviteHash`. For a developer-run server, advertise its full WebSocket URL
in `endpoint`. [Hosting options](/docs/server/#choose-where-the-authority-runs)

- **Game-specific player data** (e.g. custom chess sets, levels, skins) uses **your own ATProto lexicon** under your domain (e.g. `com.example.chess.pieceSet`), declared in `devolve.json`, referencing files uploaded to the player’s PDS with `com.atproto.repo.uploadBlob`.

---

## 2. Browser Build Folder & `devolve.json`

Output a self-contained static web folder (e.g. `build/web/`):
- Must include an HTML entry page (`index.html`).
- Max **256 files**, **256 MiB/file**, **512 MiB total**. Bluesky blobs are capped at 50 MiB. Use `devolve check` to identify large files. To upload the entire bundle to another PDS, pass `--upload-bundle-to <pds-host>` to `devolve preview` (for example, `pds.devolve.gg`).
- Never include `.env`, `*.pem`, `*.key`, `credentials.json`, private JWKs, or API keys — `devolve validate` runs an automatic pre-upload secret scanner and rejects builds containing credentials.

Minimal `devolve.json` (optional for pure static games; required for workers or Design Mode):

```json
{
  "format": 1,
  "entry": "index.html",
  "worker": {
    "abi": 1,
    "module": "backend/referee.wasm",
    "operations": {
      "move": {
        "callers": ["participant"],
        "capabilities": ["match.transition"]
      }
    }
  },
  "agent": {
    "label": "Design custom pieces",
    "instructions": "agent/design.md",
    "collection": "com.example.chess.pieceSet",
    "blobTypes": ["image/png", "model/gltf-binary"]
  }
}
```

---

## 3. Workers on the shared runtime (Wasm ABI v2)

Use the stock relay for shared state or compile a zero-import Wasm module
for your own rules. The module exports `memory`, `alloc(i32) -> i32`, and
`on_step(i32, i64, i32, i32) -> i32`. The second argument is host Unix epoch
milliseconds. The 8-byte-aligned batch contains arrival-ordered `JOIN`,
`LEAVE`, `INPUT`, and `RECONNECT` events with microsecond ages. Return an aligned 48-byte
`DevolveStepHeader` or zero. Use `SEND` or `SEND_BATCH` to emit binary
WebSocket frames. The runtime accepts modules up to 512 KiB with up to
128 pages of linear memory. [Worker and transport guide](/docs/protocol-clients/)

---

## 4. Adding Real-Time Agent Design Mode (`AgentChannel`)

To let players edit assets in real time from their own local console agent (Claude Code, Codex, Antigravity):

1. Instantiate `AgentChannel` from `package:devolve_realtime/client.dart` with the exact relay origin in `allowedRelayOrigins` and your game's live editing tools (`get_set`, `set_piece_mesh`, `set_atlas`, `capture_preview`, etc.).
2. Call `final pairing = channel.start(Uri.parse('https://realtime.devolve.gg'));` and show `pairing.prompt` (or `pairing.claudeCommand` / `pairing.codexCommand` / `pairing.mcpConfigJson`).
3. Return `AgentToolContent.png(bytes)` from preview tools so the agent sees live canvas renders (up to `4 MiB` per call).
4. Keep edits in browser RAM until the human clicks **Save**, then upload finalized binaries to the player’s PDS with `com.atproto.repo.uploadBlob` and write the game-specific lexicon record on the player's PDS.

---

## 5. Validate, Preview & Publish Loop

```sh
# 1. Validate manifest, Wasm ABI v2, size limits, and secret scan
devolve validate ./build/web

# 2. Preview locally in a browser
devolve preview ./build/web

# 3. Publish (or upload build/web in https://publish.devolve.gg)
devolve publish ./build/web
```

Always run `devolve validate` until it exits `0` before handing off to the user to publish.
