---
title: Licensing
description: How the Devolve software license applies to game developers, published content, and instance operators.
---

## What Devolve licenses

The Devolve SDK and platform software in this repository are licensed under the GNU Affero General Public License, version 3 only (AGPLv3). This includes AppView, the Game CDN, the Worker Runtime, the CLI tools and the stock Wasm workers. The client SDK has an additional permission for games, described below. Third-party components, including fonts and dependencies, retain their own licenses. [Full license and client SDK permission](/license.txt)

## Publishing a game

You retain the rights you own in your game code, art, music, writing, levels and other original work. You choose the terms on which others may use them. Publishing a release under your DID, uploading it with the CLI or serving it through a Devolve instance does not transfer copyright or apply the platform's AGPL to your work. A publicly downloadable asset still has a rights holder. If your game includes someone else's music, code or artwork, their license or permission still governs that material.

**You can ship a closed-source game with the Devolve client SDK.** The section 7 permission covers the published world model in `packages/devolve_worlds/lib`, the Dart client library in `packages/devolve_core/lib`, the optional animation library in `packages/devolve_animation/lib`, the shared blob library in `packages/devolve_atproto/lib`, the realtime client (the client, engine and browser socket entry points and `packages/devolve_realtime/lib/src/client`), and the client bindings in `packages/devolve_typescript_sdk_generator/lib`, including the generated JavaScript client and TypeScript declarations. You can compile the SDK into a native game or bundle it with browser JavaScript and keep your independent game code proprietary.

When you ship the client SDK, include its copyright notice, the license and permission, and provide the SDK's Corresponding Source as required by the AGPL. For example, if you patch the client and ship a minified game bundle, make the source of the **client version you shipped**, including your patches and the scripts needed to build it, available to recipients. Your independent game code and original assets can keep their own terms. The project’s server code, stock workers and publishing tools have the standard AGPL terms, so check those terms if you copy them into your release.

## Running an instance

Each self-hoster or instance operator is responsible for handling licensing for material published or served through their instance. Establish the publishing terms for your instance and obtain the permissions you need to host, copy, cache or distribute a release. Publishers remain responsible for having the rights they grant. Operating an instance or indexing a public AT Protocol record does not by itself grant rights to reuse the underlying game or assets.

For the platform software itself, distributing a covered binary or container carries AGPL notice and Corresponding Source obligations. If you modify an AGPL-covered server and users interact with that version over a network, section 13 requires you to prominently offer those users its Corresponding Source at no charge over the network. A source link should identify the version you actually run, including your changes. That obligation concerns the covered software. A game independently hosted on the instance keeps its own license. [GNU AGPLv3, sections 4–6 and 13](https://opensource.org/license/agpl-3-0)
