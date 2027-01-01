// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

/// The Devolve player SDK — one import for a game client.
///
/// Re-exports the minimal world kernel ([WorldInstance], [WorldModule],
/// [WorldSink], [SlotMask], transports) plus the concrete [WorldClient],
/// conditional WebSocket adapters, and the [Devolve] identity + world-join
/// facade. Universal (native + web) with zero `dart:io` in browser builds.
library;

export 'package:devolve_realtime/client.dart';

export 'src/facade/devolve_facade.dart';
export 'src/identity/es256.dart' show Es256KeyPair;
export 'src/identity/guest_migration.dart';
export 'src/records/public_records.dart' hide authorizedSessionDetails;
export 'src/records/public_did.dart';
