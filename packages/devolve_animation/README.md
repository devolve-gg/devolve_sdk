# devolve_animation — Devolve Animation SDK

Opt-in, renderer-independent animation evaluation, articulated rig bindings, Design Mode agent tools, and ATProto record storage.

## Entry points

- `package:devolve_animation/devolve_animation.dart` — pure-Dart evaluator (`AnimationClip`, `AnimationBinding`, `AnimationRig`, GLB reader, `AnimationDraft`, `AnimationSlot`, and `lib/src/spec/` fixtures). Zero package dependencies at runtime.
- `package:devolve_animation/design.dart` — Design Mode agent tool bindings (`animationDesignTools`) using `DesignTool` from `devolve_core` and `AgentToolContent` from `devolve_realtime`.
- `package:devolve_animation/records.dart` — ATProto/PDS record storage bridge (`PublicAnimationStore`) using `PublicPlayerRecords` from `devolve_core`.

## Documentation

- [Animations guide](../../docs/content/devolve-sdk/animations.md) — installing the module, playing rigid and rigged motions, wiring Design Mode, and saving to player repositories.
- [Animation format & limits](../../docs/content/reference/animation-format.md) — v2 schema, coordinate rules, channels, glTF 2.0 import subset, and `animation_*` MCP tools.
- [Three.js & Babylon.js browser examples](../devolve_typescript_sdk_generator/example/README.md) — interactive Launch Study editor, Gripper rig lab, and browser/Safari measurements.

## Verification

```sh
dart pub get
dart analyze
dart test
dart compile js --no-source-maps tool/web_compile_smoke.dart -o /tmp/animation-smoke.js
dart run tool/benchmark_animation.dart
```

### Verify recovery on a local PDS

This optional drill runs the upstream PDS on loopback with a temporary repository and two separate Dart processes. It creates a legacy record, saves a player-approved revision after an agent edit, checks stale creation/update rejection, restarts the PDS and compares CIDs, then exercises fallback, saved playback, and re-enabling writes using disposable local credentials:

```sh
cd packages/devolve_animation
dart pub get
dart test test/animation_slot_test.dart
prefix="$(mktemp -d)"
npm install --prefix "$prefix" --no-audit --no-fund @atproto/pds@0.7.2
LOG_ENABLED=0 node tool/animation_pds.mjs "$prefix"
```

Requires Node 22.22.3+ with a working `better-sqlite3` native binding.

### Local browser rollback switches

When running the local browser editor (`node example/serve.mjs` in `packages/devolve_typescript_sdk_generator`), you can rehearse feature-flag rollbacks via query parameters:

- `?write=0` — load and play the saved animation while keeping new edits in memory only.
- `?read=0` — ignore the saved document and fall back to the baseline (also locks saving).
- `?editor=0` — render the saved pose without creating a draft or Design Mode tools.
- `?effects=0` — suppress optional visual effects while retaining gameplay markers.
