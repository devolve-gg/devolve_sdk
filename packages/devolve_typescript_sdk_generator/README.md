# Devolve npm SDK

Use `devolve-sdk` in JavaScript or TypeScript to join realtime worlds over
WebSockets. The SDK delivers `Uint8Array` payloads and handles reconnects.
The game owns the payload format.

```ts
import { Devolve } from 'devolve-sdk';

const world = await Devolve.join({
  url: playUrl,
  joinToken: playTicket,
  allowedRealtimeOrigins: ['https://play.example.com'],
});
const unsubscribe = world.onBytes((payload) => render(payload));
world.sendBytes(Uint8Array.of(1, 2, 3));

// When leaving
unsubscribe();
await world.close();
```

A listener registered after `join` receives up to 32 frames buffered before the
first listener. A game using JSON can encode and decode it with
`TextEncoder` and `TextDecoder`.

## Animations

Import `devolve-sdk/animation` for playback, editing and the optional public record adapter. `openSlot` accepts independent editor, read, write and effect settings. They default to off. A confirmed save requires a current draft revision and a successful load. Use a dedicated public collection and keep the legacy record intact. See the [Animations guide](../../docs/content/devolve-sdk/animations.md), [Animation format & limits](../../docs/content/reference/animation-format.md), and [renderer examples](example/README.md) in the SDK checkout.

## Public player records

Use `await player.publicRecords(collection)` for both guests and signed-in players. Get a guest from `Devolve.deviceAccount.create(options)` or adapt an existing OAuth session once with `Devolve.authorizedPlayer({ did, pdsUrl, fetch })`. The collection exposes `save(key, value, options?)` and `load(key)`. [Guest and OAuth examples](../../docs/content/devolve-sdk/player-content.md#upload-files-and-save-a-record)

Use `Devolve.publicRepo(did).collection(nsid)` for anonymous reads. Call `load(key)` once, or `watch(key, onChange, onError)` and keep the returned unsubscribe function. [Watch examples](../../docs/content/devolve-sdk/player-content.md#load-another-players-creations)

## Build and install

```sh
dart pub get
npm run build
npm pack
```

Install the resulting archive with `npm install /path/to/devolve-sdk-0.1.0.tgz`.
The build compiles the Dart bindings to ESM and generates TypeScript
declarations from the exported signatures. [Dart bindings](lib/api.dart)

## Verify changes

Run `npm ci` in [tool/integration](../../tool/integration), then run
`npm run typecheck` and `npm run test:browser` here. The browser test uses
headless Chrome and attaches its listener after the first frame arrives.

## Registry release

From this directory, run `dart pub get`, `dart run tool/build.dart --with-source` and `npm pack --ignore-scripts` to build the npm
tarball. The tarball includes the generated ESM, declarations, license, and
the Dart source and build scripts under `build/source/`. To rebuild the
ESM from an extracted tarball, enter
`build/source/packages/devolve_typescript_sdk_generator/` and run
`dart pub get` followed by `dart run tool/build.dart`.

For pub.dev, run `python3 tool/stage_dart_sdk.py <destination>` from the
repository root. Review the staged packages and run
`dart pub publish --dry-run -C <destination>/<package>` before publishing
each. Publish in the printed order so the hosted dependencies resolve.
