---
title: What is Devolve?
description: Start here to understand Devolve, what a Game consists of, where game and player files live, and how Worlds and multiplayer fit together.
---

Devolve is a platform for builders and players to publish, discover and play games. After publishing your game via Devolve, players can discover it through the [devolve.gg/play](https://devolve.gg/play) directory and click a link to instantly launch your game in their browser.
<aside class="docs-infobox" aria-label="Note">
  <p>Devolve currently supports browser games — Three.js, WebAssembly, Flutter/Dart, Godot, Bevy, Rive, you name it. Native desktop games are also on the radar, so stay tuned!</p>
</aside>

What makes Devolve unique is that you can build games in a shared universe where players can instantly take their content from one game to another. Imagine crafting your own pieces for a 3D chess game, then having those pieces instantly available in your house in a separate virtual world like Second-Life.

This is possible because all data - directory listings, game files, player content - sits on infrastructure that *you and the player control*.

## What Is a Game?

A **Game** on Devolve has at least two parts. The **Build** is the bundle of HTML, JS and other files loaded by the player's browser when they launch your game. The **Listing** is the public card players see in the [Games hub](/docs/games-hub/) containing your game's title, icon, screenshots, and the link to launch your game.

## Where Games Live

Games are published and managed through the Devolve [publisher portal](https://devolve.gg/publish/) and [publisher CLI tool](/docs/game-publishing/). This requires an [AT Protocol](https://atproto.com/) account, the core technology we use for open games and sharing player content. Read the [AT Protocol overview](https://atproto.com/guides/overview) if you're not familiar with how it works.

You can use an existing Bluesky account or [create a Devolve account with an invite code](/docs/game-publishing/#how-at-protocol-accounts-work).

Your account provider stores your Game Listing. You can store your Game Build with the same provider or host it elsewhere, such as on your own CDN. Both the Build and the Listing are public.

When you publish a Game via Devolve, your Listing will automatically be discovered and made accessible via the [Devolve Directory](https://devolve.gg/play).

## Where Player Data Lives

Games published via Devolve don't have to store player data anywhere specific. Developers always have 100% control over their Game Client, so they are free to store player save data or user-generated content wherever they wish.

However, Devolve is built for **open games** where a player's data is stored *on his or her account*. Locking player data behind closed servers is possible, but not encouraged; this would defeat the purpose of Devolve.

Developers are encouraged to build their Game so that player data can be reused in other games. Even games that players go off and build themselves!

This does mean that players need their own AT Protocol account, but if you build your Game with the [Devolve SDK](/docs/sdk/), players don't need to sign up or login before even playing your Game. The SDK lets your Game create lightweight [invisible guest accounts](/docs/accounts/) for players as soon as they launch your game.

If players can craft their own chess pieces inside your Game, for example, the SDK lets you store these assets initially in the guest account on the Devolve server. If the user subsequently signs in with their 'actual' AT Protocol account, this data can easily be migrated.

## Key Concepts

Read on to see how the remaining pieces fit together:

- **[Devolve SDK](/docs/sdk/)** - how publishing a game with the portal or CLI differs from importing the runtime SDK for accounts, player content and multiplayer.
- **[Worlds](/docs/worlds/)** - how players create or join a shared destination inside your game, and how Worlds relate to live and persistent State.
