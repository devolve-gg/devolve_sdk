# Devolve SDK platform boundary

Every game enters the platform through AT Protocol under its developer's DID. Keep game clients, assets, guides, custom record schemas, native authorities, and presentation in the game's own project and release. Shared platform code discovers release capabilities from validated manifests.

Put runnable applications under `apps/` (`appview`, `game_cdn`, `operator_cli`, `publisher_cli`, `multiplayer_runtime`), reusable Dart libraries and SDK generators under `packages/`, ATProto schemas under `lexicons/`, and SDK documentation under `docs/`. Keep official deployment config (`devolve.gg`, Cloudflare, Coolify) out of this repository.
