# Launch study

Run the example from the SDK repository root.

```sh
(cd tool/integration && npm ci)
(cd packages/devolve_animation && dart pub get && dart test && dart run tool/benchmark_animation.dart)
(cd apps/multiplayer_runtime && dart pub get && dart test test/agent_relay_test.dart)
cd packages/devolve_typescript_sdk_generator
dart pub get
npm run build
npm run typecheck
npm run test:browser
node example/serve.mjs
```

Open http://127.0.0.1:8088/ for the local editor. No hosted account is needed. Use Chrome for the browser test. Set STORYBOARD to a writable PNG path to keep the six-frame capture. Run `node test/three.mjs` to repeat just the renderer and interaction checks. The example calls the same Design Mode handlers locally. A real game registers those handlers with the SDK and supplies its pairing-state guard.

## Gripper lab

The same server hosts http://127.0.0.1:8088/rig and http://127.0.0.1:8088/rig?engine=babylon. Both pages use a small original GLB with two joints, one hinge, one socket and a named animation. Change the jaw angle and undo to restore the imported motion. The skinned mesh uses real joint weights. A timed pulse follows the socket and the sound control opts the player into a short click.

Run `node test/articulated.mjs` to repeat both renderer checks. Set `GRIPPER_REPORT` to a writable file prefix for screenshots and a JS heap measurement across 100 draft cycles. To regenerate the fixture from the SDK root, run `python3 packages/devolve_animation/tool/build_gripper.py` and rebuild the module. See the [binding contract](../../devolve_animation/lib/src/spec/articulated.md) for transform and cue semantics.

## Measurements

On Apple M2 Pro, 32 GB, Dart 3.14.0 and Chrome 159, the original default ESM was 983,939 bytes. With the typed PNG bridge it was 984,485 bytes. The separate animation ESM was 167,323 bytes before the articulated profile, 210,677 bytes with the rig reader and sampler and 222,279 bytes with storage and rollout controls. Renderer libraries remain example-only dependencies. The standalone scene read back actual world transforms within 0.0001 units at 30, 60 and 120 Hz. Nonuniform scale, pitch and 450° spin, reverse seek, concurrent cursors and the skipped impact frame passed. An example 16-row numeric response used 1,068 bytes through the local relay. A six-tile PNG used 31,692 bytes and about 42,480 bytes encoded, with 21–29 ms observed capture times. Scene size and browser affect these figures.

The VM benchmark evaluated two 16-target samples and one event window in 74 microseconds at p95 with the articulated changes over 1,000 iterations after warmup. This excludes drawing and JS conversion. The draft tests exercise 100 close and reopen cycles. The new browser check samples a real skinned vertex and the socket at 213 frames per renderer. Maximum component errors were 1.37 × 10⁻⁸ in Three.js and 1.08 × 10⁻⁷ in Babylon.js. The timed interval, per-user audio opt-in, silent MCP preview, seek, undo and cleanup checks passed. Eight numeric samples for a socket used 1,152 JSON bytes.

On a local Chrome diagnostic run, time from navigation to the test observing a ready scene was about 124 ms in Three.js and 527 ms in Babylon.js. The p95 synchronous sample, draw submission and transform readback took 0.4 and 0.7 ms respectively. This excludes GPU completion. After ten warmups, the observed JS heap increased by about 147 kB and 296 kB respectively across 100 draft open, edit, preview and close cycles with forced collection before and after. This measures one reused canvas per renderer. It does not establish steady-state memory or measure GPU allocations. Physical-device and production relay performance remain unmeasured.

The v2 editor demonstrates a single action, one actor, scalar controls and vertical auto-keying. Vector channels are editable by command. See the [Animations guide](../../../docs/content/devolve-sdk/animations.md) and [Animation format & limits](../../../docs/content/reference/animation-format.md) for the agent protocol and [specification](../../devolve_animation/lib/src/spec/README.md) for coordinate and time rules.

## Recovery and release checks

See the [Animations guide](../../../docs/content/devolve-sdk/animations.md) for player confirmation and conditional saves, and [`packages/devolve_animation/README.md`](../../devolve_animation/README.md) for the local PDS restart drill and rollback query switches. Run `dart tool/check_dependencies.dart` at the repository root. The animation and core Dart suites include the feature matrix, a local HTTP server and two competing writers. The eight browser tests include an agent edit through the generated module, save through the SDK player client, stale writer rejection and playback after rollback. The independent PDS test used the upstream 0.7.2 server on loopback, Node 26.7.0, SQLite and two Dart processes. It verified unchanged legacy and v2 record CIDs across a server restart. It exercised no hosted account.

To repeat the isolated package check from the generator directory, run the commands below. The explicit build also works with npm lifecycle scripts disabled.

```sh
dart run tool/build.dart --with-source
consumer="$(mktemp -d)"
archive="$(npm pack --ignore-scripts --silent --pack-destination "$consumer" | tail -1)"
cp test/animation.mjs "$consumer/"
(cd "$consumer" && npm install --offline --ignore-scripts --no-audit --no-fund "./$archive" && node animation.mjs)
```

## Mobile Safari

On macOS, boot one iPhone simulator with Safari and run `node test/mobile.mjs` here after building. Pass a simulator UDID as the first argument when several are booted. This optional test starts a loopback server per renderer, opens Safari, checks the socket and pulse across 121 frames, then runs ten warmups and five blocks of 100 draft cycles on one canvas. The benchmark sends timing, layout and numeric error readings only to its own local server. Use the printed WebContent process IDs to compare the same process over time. Close unrelated simulator tabs before measuring.

| Warm run on iPhone 17 Simulator, iOS 26.5 | Three.js | Babylon.js |
|---|---:|---:|
| Time to ready scene | 155 ms | 495 ms |
| p95 synchronous seek, render submission and readback | 1 ms | 2 ms |
| p95 animation frame interval | 17 ms | 17 ms |
| Maximum socket component error | 0 | 1.08 × 10⁻⁷ |
| Active WebContent RSS after warmup | 269 MiB | 363 MiB |
| After 100 cycles | 311 MiB | 409 MiB |
| After 500 cycles | 320 MiB | 421 MiB |

Both scenes fit 402 CSS pixels. The host was the same M2 Pro. One first navigation took 4.9 seconds while Safari was starting. Treat warm timing separately. RSS rose fastest in the first 100 cycles. Over the final 100 it rose by about 0.45 MiB and 0.88 MiB respectively. These are host process resident sizes sampled without forced garbage collection, including WebKit caches and other allocations. They do not isolate retained JS heap or GPU memory. Repeat on target phones before setting device budgets.

## Babylon.js

Use the same server and open http://127.0.0.1:8088/babylon. Scrub the shuttle. Run `node test/babylon.mjs` for Chrome checks against real world matrices with a rotated and translated unit-scale parent. This test also runs in `npm run test:browser`. The adapter reflects Z and adjusts rotation signs when the scene uses left-handed coordinates. It leaves the game's handedness unchanged. The measured maximum component error was below 0.000001. Both browser examples consume the same generated opt-in module. Neither has a renderer dependency in the distributed SDK.

The [C# example](../../devolve_core/example/unity/README.md) describes the separate offline evaluator and pending Unity Editor checks.
