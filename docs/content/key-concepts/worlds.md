---
title: Worlds
description: What it means to create, own or join a World, and how a World differs from its game state.
---

A **World** is a shared destination that players can visit inside a
[game](/docs/#what-is-a-game). This could be a single match between two chess players, or
a shard supporting hundreds of simultaneous players in an MMORPG. No matter which, a World is just a single record describing
the Game it's attached to, how many players can join at any given time, and optionally, some access restrictions (who can join)
and expiry date (when the World becomes unavailable).

## Who creates a World?

A World is just a record in an AT Protocol repository, so anyone can create
one by publishing it to their own repository. You don't even need the Devolve
SDK to do so!

Creating a World doesn't mean much on its own, though. You - the game developer - 
need to decide which Worlds your Game Client will recognise. 

For a chess game, you might want players to create their own Worlds and invite friends. For an MMORPG, you might want to create an [official publisher World](/docs/mmorpg-walkthrough/) for players to connect to.

## World vs. State

Likewise, you decide how to draw the line between a World and its *State*. Think of a World more like a *destination*, and the State is what's actually *in* that World. 

In a chess game, the World might be a single table, with the *State* recording the position of every piece on the board, who is playing White and Black, whose turn is next, and so on. A World in an MMORPG might be a single shard, with the State containing every player's location, character stats, loot, and so on.

The distinction between World and State is just a mental model. Devolve doesn't force you into any specific paradigm; you're free to choose whichever approach makes sense for your specific game.

If you're building a chess game, you're free to design your game so that a player creates a new World for every new match and embeds the State directly in that World record. Alternatively, you may wish to create one World for each player, then update the State whenever one match finishes and another begins.

However, there are two design considerations you should keep in mind when deciding how to draw the line between World and State, and where to store State.

### Live State vs. Persistent State

The first is that *live State* should be distinguished from *persistent State*.

Live State needs to be updated multiple times per second; think player velocities, collisions, animations, things like that. Persistent State is data saved to durable storage (ideally, in an AT Protocol account) so the World State survives after everyone closes their client. 

Persistence layers have rate limits (including AT Protocol accounts), and it's usually neither feasible nor desirable to write high-frequency *live State* data to persistent storage. 

A correspondence chess match could conceivably *only* use persisted state by saving each move to one (or both) players' AT Protocol account. You can reasonably expect an AT Protocol server to respond in less than one second, so that approach is completely feasible for a slow-moving turn-based game. An arena shooter might *only* use Live State; one player creates the World, all other players connect directly via WebSocket and apart from the World, nothing ever gets persisted. An MMORPG could use both: Live State while people run around, but checkpointing every minute to keep the overall World State in persistent storage.

### Owning a World vs. Owning its State

The second is that owning a World shouldn't always give you the ability to control its State.

Just because someone creates an MMORPG World and invites their friends shouldn't mean they get to decide everything *in* that World. The game won't be fun if the Owner can simply gift themselves infinite loot!

Even in chess games, there are reasons not to give the World owner control of the State - nothing stops them from going rogue and hacking their client to add captured pieces back on the board.

## Separating World and State

For persistent State, we encourage you to design your game so that this can be stored in each player's AT Protocol account. That's what makes Devolve unique after all - shared worlds with player-centric content.

For live State, you have a couple of options. For low-stakes games, you might be happy to simply trust clients and accept the (low) risk of cheating. For this type of game, Devolve runs a [Relay service](/docs/relay/) - all players connect to the relay, and one player (usually the World Owner) broadcasts live State updates via the relay.

If you only need server-side integrity for physics, Devolve also runs a [Realtime Physics service](/docs/realtime-physics/) to make sure that all players respect gravity, no one's running through walls, and so on. 

<a id="game-authority"></a>
For anything more advanced, you can even publish a custom WebAssembly module alongside your game to run on Devolve's [managed runtime](/docs/custom-wasm/). This also provisions a Game Authority identity that you can trust to write persistent State to its AT Protocol account!

The Devolve SDK is designed to be as flexible as possible. Treat these as guidelines and options, not stringent requirements.

## What's next?

- Ready to ship a build? Head to **[Publish your first game](/docs/game-publishing/)**.
- Jump into **[Creating & Joining Worlds](/docs/creating-worlds/)**, **[World State](/docs/updating-world-state/)**, and **[Multiplayer](/docs/multiplayer/)** (**[Relay](/docs/relay/)**, **[Physics](/docs/realtime-physics/)**, **[Custom WebAssembly](/docs/custom-wasm/)**) under **Devolve SDK**.
