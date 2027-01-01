---
title: Animations
description: Evaluate portable, data-only player animations across any renderer, let players refine them with Design Mode agents, and save approved motions to their AT Protocol repository.
---

If you want players to customize how their chess pieces leap, characters emote, or abilities play out, you face two hard problems: you can't safely run untrusted animation scripts from other players, and locking motions to a single engine's scene format prevents creations from moving between games.

Devolve provides an **opt-in animation module** (`devolve_animation` in Dart, `devolve-sdk/animation` in TypeScript/JavaScript) built around portable, data-only JSON clips (`devolve.animation` v2). Players can author motions by hand or with their local AI harness in [Design Mode](/docs/player-agents/), save approved motions to their own AT Protocol repository, and every client plays them safely in any renderer (Three.js, Babylon.js, Flutter, Unity, or custom WebGL) with automatic fallback to your game's baseline motion.

> Games that don't use portable animations only depend on `devolve_core` (or the root `devolve-sdk` import) and never bundle this module.

## Install the animation module

### Dart

Add `devolve_animation` alongside `devolve_core` in `pubspec.yaml`:

```sh
dart pub add devolve_animation
```

`devolve_animation` exposes three entry points so you only pull in the layers you use:

- `package:devolve_animation/devolve_animation.dart` — pure-Dart evaluator, `AnimationRig`, GLB reader, `AnimationDraft`, and `AnimationSlot` (zero package dependencies at runtime).
- `package:devolve_animation/design.dart` — ready-made Design Mode MCP tools (`animationDesignTools`).
- `package:devolve_animation/records.dart` — AT Protocol public repository adapter (`PublicAnimationStore`).

### TypeScript

Install `devolve-sdk` and import from the separate `devolve-sdk/animation` subpath:

```ts
import { compile, validate, readGlb, createDraft, openSlot, publicAnimationStore } from 'devolve-sdk/animation';
```

Built-in JSON Schema and reference fixtures are also exported under `devolve-sdk/animation/spec/*`.

## Play a portable motion

An animation document is pure JSON describing tracks (progress, lift, side offset, position, scale, pitch, spin) and timed events (gameplay markers, optional visual effects, and opt-in audio cues). It never references URLs or executable code.

At runtime, your game supplies **bindings**—each actor's world-space `start` and `end` points, unit size, and rest orientation—plus the list of effect IDs your game supports. The evaluator compiles the document against those bindings and returns deterministic poses and ordered events for any timestamp.

### Dart

```dart
import 'package:devolve_animation/devolve_animation.dart';

final bindings = {
  'actor': AnimationBinding(start: [0, 0, 0], end: [0, 0, -2], unit: 1),
};
final effects = {'landing-dust'};

final problems = AnimationClip.validate(document, bindings, effects: effects);
if (problems.any((d) => d['code'] != null)) {
  throw StateError('Invalid animation: $problems');
}

final clip = AnimationClip.compile(document, bindings, effects: effects);
final playback = clip.start();
final initial = playback.advance(0);     // delivers t=0 events and rest pose
final apex = playback.seek(300);         // silent reposition; no events fired
final impact = playback.advance(850);    // delivers events in (300, 850] in order
playback.dispose();
```

### TypeScript

```ts
import { compile, validate } from 'devolve-sdk/animation';
import motion from 'devolve-sdk/animation/spec/launch-strike.json' with { type: 'json' };

const bindings = { actor: { start: [0, 0, 0], end: [0, 0, -2], unit: 1 } };
const effects = ['landing-dust'];

const problems = validate(motion, bindings, effects);
if (problems.some((d) => d.code)) {
  throw new Error(JSON.stringify(problems));
}

const clip = compile(motion, bindings, effects);
const playback = clip.start();
const initial = playback.advance(0);
const apex = playback.seek(300);
const impact = playback.advance(850);
playback.dispose();
```

A few rules keep playback predictable across engines:

- **Apply poses from rest** on every frame rather than accumulating deltas.
- **Drive all actors from one monotonic clock**, and call `dispose()` when an animation is interrupted so temporary effects clean up.
- **Pure sampling (`sample` / `sampleFrame`) and `seek` never fire events or play sound.**
- **Game rules stay authoritative.** Use `marker` events to sync visuals with gameplay, never to decide match outcomes. If an optional `effect` ID isn't available in your game, the evaluator skips it cleanly while still delivering gameplay markers.

## Animate an articulated GLB rig

By default, clips use the **rigid profile** (whole-object path motion, scale, pitch, and spin). To animate skeletal hierarchies, joint rotations, attachment sockets, visibility, material opacity/emissive multipliers, timed effect intervals, or embedded glTF clips, pass an `AnimationRig` to `compile`, `validate`, or `AnimationDraft`.

Your game pins the immutable GLB asset in its own catalog and explicitly lists which node names, read-only sockets, materials, and sound IDs an animation is allowed to target.

### Dart

```dart
import 'dart:typed_data';
import 'package:devolve_animation/devolve_animation.dart';

AnimationClip bindGripper(Uint8List glbBytes, Json document) {
  final rig = AnimationRig.fromGlb(
    glbBytes,
    root: 'actor',
    sockets: {'outlet'},
    materials: {'alloy'},
    sounds: {'click'},
  );
  return AnimationClip.compile(
    document,
    {
      'actor': AnimationBinding(start: [0, 0, 0], end: [0, 0, -1]),
      'beacon': AnimationBinding(start: [0, 1, -2], end: [0, 1, -2]),
    },
    rig: rig,
    effects: {'pulse'},
  );
}
```

### TypeScript

```ts
import { readGlb, compile } from 'devolve-sdk/animation';
import action from 'devolve-sdk/animation/spec/gripper.json' with { type: 'json' };
import vectors from 'devolve-sdk/animation/spec/gripper-vectors.json' with { type: 'json' };

export function bindGripper(glbBytes: Uint8Array) {
  const rig = readGlb(glbBytes, vectors.catalog);
  return compile(action, vectors.bindings, vectors.effects, rig);
}
```

If your scene hierarchy isn't loaded from a GLB, construct a rig directly with `AnimationRig.fromJson` (parent-first nodes with rest transforms).

When rendering an articulated frame (`clip.sampleFrame(ms)` or `playback.advance(ms)`):

- Apply local TRS from `poses` onto matching nodes. Each node's `rotation` quaternion already includes its rest rotation—do not apply the informational pitch/spin angles a second time.
- Read world-space socket and effect positions from indices `12–14` of the column-major 4×4 matrices in `world`.
- Reconcile timed `activeEffects` by ID each frame and destroy instances that are no longer active. Do not respawn an interval as a one-shot if a frame skips past its end.
- **Audio is opt-in.** Pass `clip.start(audio: true)` (Dart) or `clip.start(true)` (TypeScript) only for player-approved playback, and check mute/volume in your mixer. Automated previews and seeks stay silent.

See [Animation format & limits](/docs/animation-format/) for the full glTF 2.0 import subset, channel semantics, and byte/node budgets.

## Refine animations in Design Mode

Because animations are structured JSON with stable track and keyframe IDs, players can pair their local AI harness through [Design Mode](/docs/player-agents/) and collaborate on a motion in real time.

Instead of inventing your own MCP tool schema, create one `AnimationDraft` per open rehearsal slot and merge `animationDesignTools(...)` into your `devolve.registerDesignMode(...)` call.

### Dart

```dart
import 'package:devolve_animation/design.dart';
import 'package:devolve_core/devolve_core.dart';

final draft = AnimationDraft(
  session: freshSessionId,
  slot: 'launch',
  baseline: baselineDoc,
  bindings: bindings,
  effects: {'landing-dust'},
);

devolve.registerDesignMode(
  label: 'Animation Workshop',
  instructions: 'Sample poses numerically before requesting storyboard captures.',
  onEnter: () => workshop.openStage(),
  onExit: () => workshop.closeStage(),
  tools: [
    ...existingTools,
    ...animationDesignTools(
      () => workshop.currentDraft,
      active: () => workshop.isRehearsing,
      preview: (action, timeMs) => workshop.previewSilently(action, timeMs),
      storyboard: (times) => workshop.captureStoryboardPng(times),
    ),
  ],
);
```

### TypeScript

```ts
import { createDraft } from 'devolve-sdk/animation';

const draft = createDraft({
  session: crypto.randomUUID(),
  slot: 'launch',
  baseline: baselineDoc,
  bindings,
  effects: ['landing-dust'],
  active: () => workshop.paired && workshop.isRehearsing,
  preview: (action, timeMs) => workshop.previewSilently(action, timeMs),
  changed: () => workshop.redraw(),
  storyboard: (times) => workshop.captureStoryboardPng(times),
});

devolve.registerDesignMode({
  label: 'Animation Workshop',
  instructions: 'Sample poses numerically before requesting storyboard captures.',
  onEnter: () => workshop.openStage(),
  onExit: () => workshop.closeStage(),
  tools: { ...existingTools, ...draft.tools },
});
```

How the shared draft keeps editing safe:

- **Player and agent share one revisioned draft.** Player UI controls call `draft.edit`, `draft.undo`, and `draft.redo`. The agent inspects `animation_capabilities`, `animation_scene`, `animation_get`, and `animation_sample`, then submits transactional batches via `animation_patch` guarded by `expectedRevision` and `requestId`.
- **Numeric inspection first, images optional.** `animation_sample` returns exact positions, quaternions, and event timestamps in ~1 KiB of JSON. If you wire up `storyboard`, `animation_storyboard` requests up to six timestamps and returns one PNG (capped at 128 KiB), automatically cancelling stale captures if the draft closes or changes mid-render.
- **Agents can edit rehearsals, never publish.** None of the `animation_*` tools write to AT Protocol. Keep the draft open if an agent disconnects so the player keeps their work, and call `draft.close()` when leaving rehearsal or switching slots. Make sure `active` returns `false` during live gameplay or after pairing expires.

## Save and load player animations

When a player likes a rehearsed motion and wants to keep or share it publicly, store it in a dedicated game-owned collection on their AT Protocol repository (declared under `playerCollections` in `devolve.json`, just like other [Player content](/docs/player-content/)). Keep a separate record key per animation slot and leave legacy records in their original collection.

`AnimationSlot` wraps loading, fallback, optional draft creation, and player-confirmed saving behind four independent feature flags (`editor`, `read`, `write`, `effects`)—all off by default so you can roll out read-only playback before enabling authoring or writes.

### Dart

```dart
import 'package:devolve_animation/records.dart';
import 'package:devolve_core/devolve_core.dart';

final slot = await AnimationSlot.open(
  store: PublicAnimationStore(
    player.publicRecords('com.example.chess.animation'),
  ),
  session: sessionId,
  slot: 'knight-capture',
  baseline: baselineDoc,
  bindings: bindings,
  effects: {'landing-dust'},
  features: const AnimationFeatures(
    editor: true,
    read: true,
    write: true,
    effects: true,
  ),
);

// Wire this handler only to an explicit Save button in your player UI:
Future<void> onPlayerClickSave() async {
  final draft = slot.draft;
  if (!slot.canSave || draft == null) return;
  final expectedRevision = draft.revision;
  if (!await confirmPublicSave()) return;
  await slot.save(expectedRevision: expectedRevision, confirmed: true);
}
```

### TypeScript

```ts
import { openSlot, publicAnimationStore } from 'devolve-sdk/animation';

export async function openKnightSlot(player, baseline, bindings, controls) {
  const records = await player.publicRecords('com.example.chess.animation');
  return openSlot({
    session: crypto.randomUUID(),
    slot: 'knight-capture',
    baseline,
    bindings,
    store: publicAnimationStore(records),
    effects: ['landing-dust'],
    features: { editor: true, read: true, write: true, effects: true },
    active: () => controls.paired && controls.rehearsing,
    preview: (action, ms) => controls.previewSilently(action, ms),
    changed: () => controls.redraw(),
  });
}

export async function saveFromPlayerButton(slot) {
  if (!slot.canSave || !slot.draft) return;
  const expectedRevision = slot.draft.revision;
  if (!confirm('Publish this animation to your public repository?')) return;
  return slot.save({ expectedRevision, confirmed: true });
}
```

What `AnimationSlot` and `PublicAnimationStore` handle for you:

- **Safe fallback on load:** If another player's saved animation is missing, malformed, exceeds limits, or targets nodes your client doesn't support, `slot.clip` falls back cleanly to your `baseline` and locks `slot.canSave` rather than overwriting or crashing.
- **Optimistic concurrency:** The first save uses create-only semantics; updates require the previously loaded or acknowledged CID. If a newer version was saved from another tab or a draft edit happens during confirmation, the save is rejected cleanly so the player can review before retrying.
- **Clean slot lifecycle:** Close and reopen the slot whenever feature flags, the signed-in player, the action key, or bindings change.

## Next steps

- Read **[Animation format & limits](/docs/animation-format/)** for the full v2 JSON schema, coordinate conventions, articulated channel rules, glTF 2.0 import limits, and the complete `animation_*` MCP tool reference.
- To run the interactive Three.js and Babylon.js reference scenes (including the Gripper rigged-mesh lab) or the local PDS recovery drill from an SDK checkout, see `packages/devolve_animation/README.md` and `packages/devolve_typescript_sdk_generator/example/README.md` in the repository.
