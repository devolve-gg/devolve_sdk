---
title: Animation format & limits
description: Devolve animation v2 document schema, coordinate rules, rigid and articulated channels, glTF 2.0 rig import limits, default budgets, and Design Mode MCP tools.
---

This reference documents the `devolve.animation` version 2 format, evaluator guarantees, glTF 2.0 rig import subset, and Design Mode MCP tool surface implemented by `packages/devolve_animation` and exported to JS/TS as `devolve-sdk/animation`.

For a walkthrough with Dart and TypeScript examples, see [Animations](/docs/animations/).

The normative JSON Schema and conformance test vectors ship inside the repository at `packages/devolve_animation/lib/src/spec/` and on npm under `devolve-sdk/animation/spec/`:

- `animation.schema.json` — JSON Schema (draft 2020-12) for the v2 document shape.
- `launch-strike.json` & `vectors.json` — rigid profile fixture and positive/negative evaluator test cases.
- `gripper.glb`, `gripper.json`, `gripper-vectors.json` & `articulated.md` — articulated rig fixture, binding contract, and verification vectors.

> The JSON Schema validates document shape. Always run `AnimationClip.validate` / `compile` to enforce monotonic keyframe ordering, cross-document ID uniqueness, binding checks, and budgets. Bound raw byte length before decoding untrusted input.

---

## 1. Document envelope & default budgets

A document is a UTF-8 JSON object with unique member names, `"format": "devolve.animation"`, `"version": 2`, a document `"id"`, positive integer `"durationMs"`, `"tracks"`, `"events"`, and optional `"native"` clip selection.

| Resource | Default limit | Notes |
| --- | --- | --- |
| Compact UTF-8 document size | `65,536` bytes | Hosts may pass tighter `AnimationLimits` |
| Clip duration (`durationMs`) | `1..10,000` ms | Integer milliseconds |
| Tracks per clip | `32` | One writer per `(target, channel)` pair |
| Total keyframes | `256` | Strictly increasing integer `t` in `[0, durationMs]` per track |
| Events per clip | `64` | Ordered by time, then file order |
| Operations per `animation_patch` batch | `64` | Transactional: malformed op rolls back entire batch |
| Numeric samples per `animation_sample` call | `32` timestamps | Up to 8 targets explicitly (default 4 on rigs) |
| Storyboard capture (`animation_storyboard`) | `6` timestamps, `128 KiB` PNG | Optional host callback; cancelled on close/edit |
| Draft history & request-ID cache | `32` entries each | Reload draft after old request IDs expire |

All IDs match `^[A-Za-z][A-Za-z0-9_.-]{0,63}$` and must be unique across the entire document (references excepted). These are local authoring defaults; [Managed limits & quotas](/docs/limits/) apply independently to AT Protocol records and live services.

---

## 2. Coordinate system, bindings & interpolation

- **Handedness:** Right-handed with `+Y` up, `+X` right, `-Z` forward. Left-handed renderers (such as Babylon.js) reflect Z and adjust rotation signs in their adapter without mutating the document.
- **Root bindings:** Each binding supplies `start` and `end` XYZ points, positive `unit` size (default `1`), horizontal `facing` (default `[0, 0, -1]`), rest `scale` (default `[1, 1, 1]`), and rest `pitch` / `spin` in degrees (default `0`).
  - `right = normalize((end - start) × up)`, falling back to `facing` when horizontal length is zero.
  - World position for path roots: `start + progress × (end - start) + unit × (side × right + lift × up)`.
  - Transform order: `T × Ry(spin) × Rx(pitch) × S` (rigid) or `translation × restRotation × authoredRotation × scale` (articulated). Always recompute from rest on every sample.
- **Local rig nodes:** Child `position` is parent-local in binding units (added to parent-local rest translation). Only root bindings may write `path.*` channels; read-only sockets inherit transforms and cannot be targeted by tracks.
- **Clamping & easing:** Finite sample times clamp to `[0, durationMs]` and hold endpoints. Between keys, the left key's `ease` controls normalized fraction `x`:
  - `"linear"` (default): `x`
  - `"step"`: `0` until the right key
  - `"smoothstep"`: `x²(3 - 2x)`
  - `[x1, y1, x2, y2]`: cubic Bézier with control points in `[0, 1]` and `x1 ≤ x2` (supported on numeric and quaternion keys)
- **Conformance tolerances:** `0.0001` units for positions, `0.1°` for angles, exact match for event IDs and timestamps.

---

## 3. Channels, events & embedded clips

### Channels

| Channel | Profile | Value type | Semantics |
| --- | --- | --- | --- |
| `path.progress` | Rigid (roots only) | Scalar | Fraction along `start → end` |
| `path.side` | Rigid (roots only) | Scalar | Lateral offset in `unit × right` |
| `path.lift` | Rigid (roots only) | Scalar | Vertical offset in `unit × up` |
| `position` | Rigid / Articulated | `[x, y, z]` | Local XYZ offset added to rest (mutually exclusive with `path.*` on roots) |
| `scale` | Rigid / Articulated | `[x, y, z]` | Componentwise multiplier on rest scale |
| `pitch` | Rigid / Articulated | Scalar (degrees) | Additive unwrapped X-axis rotation (mutually exclusive with `rotation`) |
| `spin` | Rigid / Articulated | Scalar (degrees) | Additive unwrapped Y-axis rotation (mutually exclusive with `rotation`) |
| `rotation` | Articulated | `[x, y, z, w]` | Normalized quaternion, shortest-arc slerp, composed as `rest × offset` |
| `visible` | Articulated | Boolean (`step` only) | Default `true`; hides descendants through scene hierarchy |
| `material.opacity` | Articulated | Scalar in `[0, 1]` | Linear multiplier on the node's approved material (default `1`) |
| `material.emissive` | Articulated | Scalar in `[0, 16]` | Linear multiplier on the node's approved material (default `1`) |

### Events

| Kind | Required fields | Optional fields | Behavior |
| --- | --- | --- | --- |
| `marker` | `id`, `t`, `name` | — | Symbolic gameplay cue delivered in `(previous, current]` (`t=0` on `start()`). Never skipped for missing effects. |
| `effect` | `id`, `t`, `target`, `ref`, `optional: true` | `durationMs`, `destination` (target ID or `[x,y,z]`), `seed` (`0..2147483647`), `intensity` (`0..4`) | One-shot cue when `durationMs` is omitted; half-open `[t, t + durationMs)` interval exposed in `activeEffects` (with `ageMs`, world origin, and destination) when present. Unrecognized `ref` emits a diagnostic and is skipped cleanly. |
| `audio` | `id`, `t`, `target`, `ref`, `optional: true` | `gain` (`0..1`, default `1`) | Game-declared sound ID. Delivered only when playback starts with `audio: true`; suppressed during `seek`, sampling, and agent previews. |

### Embedded native clips (`native`)

Top-level `"native": {"ref": "<clipId>", "t": <startMs>}` plays one named embedded rig animation starting at `t`, holding rest before `t` and the final pose afterward. Native channels (`translation`, `rotation`, `scale` with `LINEAR` or `STEP` interpolation) only affect local nodes and cannot overlap with authored tracks targeting the same node channel.

---

## 4. GLB 2.0 import limits

`AnimationRig.fromGlb` / `readGlb` accepts a constrained [glTF 2.0](https://registry.khronos.org/glTF/specs/2.0/glTF-2.0.html) binary subset. Validate bytes before mounting and fall back to the prior asset on `AnimationProblem` (Dart) or a thrown error (JS).

| Resource | Accepted profile |
| --- | --- |
| Container | Up to `4 MiB`, JSON chunk up to `256 KiB`, one scene at index `0`, one embedded binary buffer |
| Hierarchy | Up to `128` named nodes in `24` levels, one skin with up to `64` joints, named read-only sockets |
| Geometry | Up to `32` meshes, one indexed triangle primitive per mesh, `65,536` total vertices, `131,072` triangles |
| Skin | Four influences, unsigned byte or unsigned short joint indices, normalized float weight sums |
| Materials | Up to `32` named, untextured PBR materials; external references, images, extensions, morph targets, and sparse accessors are rejected |
| Native motion | Up to `16` named animations, `128` channels each, `LINEAR` or `STEP` local TRS, `4,096` keys per channel, `16,384` keys overall |
| Decoded data | `16 MiB` decode budget (counting `8` bytes per visited accessor component); GPU/renderer buffers are accounted separately |

---

## 5. Design Mode MCP tools (`animation_*`)

`animationDesignTools(...)` (Dart) and `createDraft(...).tools` (TypeScript) expose 11 tools by default, plus `animation_storyboard` when the host provides a `storyboard` capture callback.

| Tool | Role | Key arguments |
| --- | --- | --- |
| `animation_capabilities` | Discover active limits, units, rig presence, and storyboard support | *(none)* |
| `animation_scene` | List rehearsal targets, available effects, and up to 32 rig nodes | `offset` (follow `nextOffset` to page) |
| `animation_get` | Read the active draft document, `session`, `slot`, and `revision` | *(none)* |
| `animation_patch` | Apply up to 64 transactional operations by ID | `session`, `slot`, `expectedRevision`, `requestId`, `operations` |
| `animation_validate` | Validate the current draft or a proposed operation batch without mutating | `operations` (optional) |
| `animation_sample` | Return up to 32 numeric poses (world XYZ, local TRS, material factors) and exact cue times | `times`, `targets` (1–8) |
| `animation_preview` | Control silent rehearsal playback | `action` (`play`, `pause`, `stop`, `seek`), `timeMs` |
| `animation_template` | Propose reusable patch operations without mutating the draft | `template` (`leap`, `dash`, `recoil`), `target`, `strength` (`(0, 3]`) |
| `animation_diff` | List changed IDs versus baseline or saved checkpoint | `saved` (boolean) |
| `animation_undo` | Undo the most recent eligible agent batch | `session`, `slot`, `expectedRevision`, `requestId` |
| `animation_redo` | Redo the most recent eligible agent batch | `session`, `slot`, `expectedRevision`, `requestId` |
| `animation_storyboard` | *(Optional)* Render up to 6 timestamps and return metadata + 1 PNG (`≤ 128 KiB`) | `times` (1–6) |

**Supported `animation_patch` operations:** `setKeyValue`, `moveKey`, `insertKey`, `replaceKey`, `deleteKey`, `addTrack`, `removeTrack`, `addEvent`, `removeEvent`, `retime`, `setNative`, `rename`, and `reset`.

- Write tools require matching `session`, `slot`, `expectedRevision`, and an idempotent `requestId`. Retrying an identical `requestId` returns the cached response; stale revisions return `revision_conflict`.
- In-flight `animation_storyboard` captures return `capture_cancelled` if the draft closes, switches, receives an edit, or loses active rehearsal state, and `image_too_large` if the PNG exceeds `128 KiB`.
- Custom JS Design Mode tools returning PNG frames can return `{ kind: "devolve.design.png", bytes, metadata }` (with `bytes` as a `Uint8Array`) instead of embedding base64 images inside JSON text.

---

## 6. Storage record format & feature flags

`PublicAnimationStore` stores each animation in a game-owned AT Protocol collection (one record key per slot) as a two-field record containing `$type` (added by the repository client) and `"animation"` (the compact v2 JSON string, preserving fractional numeric values). Never store secrets, binary media, or private player data in the record.

`AnimationSlot.open` / `openSlot` snapshots four independent feature flags (all `false` by default):

| Flag | When `true` | When `false` |
| --- | --- | --- |
| `editor` | Creates a shared `AnimationDraft` and Design Mode tools | Playback only; no draft or tools |
| `read` | Loads the player's saved record for `slot` | Plays the supplied `baseline` without contacting storage |
| `write` | Enables player-confirmed saves after a successful load (`canSave`) | Keeps edits in memory only |
| `effects` | Binds the game's available effect IDs | Skips optional effects while retaining their definitions and gameplay markers |
