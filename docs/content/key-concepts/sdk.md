---
title: Devolve SDK
description: How publishing a game differs from integrating the Devolve SDK, when you need the SDK, and how different engines use it.
---

Before reading on, you should know that *you don't have to use the Devolve SDK to publish a game via Devolve*.

If you already have your game files in a local folder on your machine, you can publish right now through the Devolve [publisher portal](https://devolve.gg/publish/) or [CLI](/docs/game-publishing/) without adding a single line of Devolve code to your project.

But Devolve is unique because it helps you create *real-time, shared world* games. The Devolve SDK exists to make it easier for you to make games where players can *create and move their own data from game to game* -  even games that players themselves build.

Here's a few of the key features that the Devolve SDK offers.

## Guest Accounts

Consider a game where players craft their own 3D chess pieces. You want to store mesh and texture data in the player's own repository, but you don't want to force players to sign in or create an account as soon as they launch your game.

The Devolve SDK gives you a better option, letting you create lightweight [invisible guest account](/docs/accounts/) as soon as a player opens your Game. Player data, including user-generated assets, can be stored straight into that guest account right away.

If they sign in later with their "real" AT Protocol account, the SDK lets you migrate their saved data transparently. 

## Agent/Harness Integration

AI agents/harnesses (Codex, Antigravity, DeepSeek Harness, etc) are not only getting more popular, they're getting more capable of generating high-quality 3D environments, assets, shaders and animations.

The Devolve SDK provides first-class support for [Design Mode](/docs/player-agents/), which lets players connect local harnesses to your Game to craft in-game content. If you also want players and agents to customize portable, renderer-independent motions without running untrusted scripts, see the optional [Animations](/docs/animations/) module.

## Multiplayer & Physics

Adding multiplayer to a game usually means deploying your own WebSocket servers, building an invite system, and many others. The Devolve SDK lets you create instant multiplayer games, with relays and servers hosted on the managed [devolve.gg](https://devolve.gg) platform.

The Devolve SDK makes it easy to implement multiplayer worlds with shared physics via `ReactPhysics3D` (`Box3D` coming soon). You can even write your own server, compile to WebAssembly and deploy via our managed platform.

## Installing the SDK

Once the SDKs are released to pub.dev and npm, add the package to your Dart, Flutter, TypeScript, or JavaScript project.

### Dart

```sh
dart pub add devolve_core
```

For portable player-authored animations and Design Mode motion tools, opt in to the companion package:

```sh
dart pub add devolve_animation
```

### TypeScript

```sh
npm install devolve-sdk
```

Games that opt in to portable animations import them from the separate `devolve-sdk/animation` subpath so games that don't use animations never bundle it.

## Other engines (Godot, Bevy, Rust, C++)

The official Devolve SDK is currently built for Dart/Flutter and TypeScript/JavaScript. Game engines that support web builds can use `devolve-sdk` via their standard browser JS bridge (`JavaScriptBridge` for Godot, `wasm-bindgen` for Bevy/Rust, `.jslib` for Unity WebGL or `EM_JS` for C++/Emscripten). 

## What's next?

- Read **[Worlds](/docs/worlds/)** next to finish the core concepts.
- Ready to write code? Start with **[Authenticating](/docs/accounts/)** or **[Multiplayer](/docs/multiplayer/)** under the **Devolve SDK** section on the left, or jump to **[Publish your first game](/docs/game-publishing/)** if you don't need the SDK yet.
