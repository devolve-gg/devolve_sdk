/// Stable AT Protocol values shared by the Dart and generated npm SDKs.
abstract interface class WorldValue implements Enum {
  String get wireValue;
}

/// Where the simulation runs, independent of who owns the world record.
enum WorldHosting implements WorldValue {
  player('player'),
  publisher('publisher'),
  managed('managed');

  const WorldHosting(this.wireValue);
  @override
  final String wireValue;
}

/// Lifecycle state of a World.
///
/// Stored AT Protocol records carry [active] or [paused]. Once an optional
/// `expiresAt` deadline passes, the effective status is [expired].
enum WorldStatus implements WorldValue {
  active('active'),
  paused('paused'),
  expired('expired');

  const WorldStatus(this.wireValue);
  @override
  final String wireValue;

  /// Status values valid in a stored `gg.devolve.world` record.
  static const List<WorldStatus> storedValues = [active, paused];

  static WorldStatus? tryParse(String value) {
    for (final status in values) {
      if (status.wireValue == value) return status;
    }
    return null;
  }

  static WorldStatus? tryParseStored(String value) {
    for (final status in storedValues) {
      if (status.wireValue == value) return status;
    }
    return null;
  }
}
