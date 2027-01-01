# Devolve publishing SDK

Import `package:devolve_publishing/devolve_publishing.dart` to validate a game build, upload its files, check release readiness, and publish a listing under the developer’s DID. The package also provides the catalog and directory types used by the Devolve node.

The [Dart Publisher CLI](../../apps/publisher_cli) and browser publisher clients supply files and an authorized repository transport. Both use the same release and listing APIs. The package runs on Dart VM, web JavaScript, and web Wasm. It uses [devolve_atproto](../devolve_atproto) for verified blob uploads and content identifiers. Use `ListingSnapshot.capture` to preserve a reviewed listing and `ListingSnapshot.restore` to check its saved assets before promotion.

- [Developer publishing workflow](../../docs/content/publish-a-game/game-publishing.md)
- [Catalog and directory API](../../docs/content/reference/games-hub.md)
- [Publishing lexicons](../../lexicons)
