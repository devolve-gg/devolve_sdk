part of '../facade/devolve_facade.dart';

extension on GameWorlds {
  /// The gateway resolves the catalog's pinned build and validates its manifest.
  /// When a release bundles a room-worker module, validates capacity and pins
  /// the verified module CID; stock-relay and physics games require no Wasm blob.
  Future<Map<String, dynamic>> _workerConfig(int capacity) async {
    if (capacity < 1 || capacity > 64) {
      throw RangeError.range(capacity, 1, 64, 'capacity');
    }
    final origin = gateway;
    if (origin == null) {
      return const <String, dynamic>{};
    }
    final game = GameWorlds._catalog.firstMatch(gameUri)!;
    final did = game[1]!;
    final publisher = did.startsWith('did:plc:') ? did.substring(8) : did;
    final release = await _get(
      origin.resolve('/g/$publisher/${game[2]}/release.json'),
    );
    final services = release['services'];
    final worker = release['worker'];
    final files = release['files'];
    final hasRoomWorker =
        services is List && services.contains('stateful-worker');
    if (!hasRoomWorker) {
      return const <String, dynamic>{};
    }
    if (!services.contains('stateless-worker') ||
        worker is! Map ||
        files is! List) {
      throw const FormatException('Invalid release world worker');
    }
    final module = worker['module'], policy = worker['world'];
    if (module is! String ||
        !module.endsWith('.wasm') ||
        policy is! Map ||
        policy['callers'] is! List ||
        (policy['callers'] as List).isEmpty) {
      throw const FormatException('Invalid release world worker');
    }
    final ticks = policy['tickHz'], max = policy['capacity'];
    if (ticks is! int ||
        ticks < 0 ||
        ticks > 60 ||
        max is! int ||
        max < 1 ||
        max > 64) {
      throw const FormatException('Invalid release world policy');
    }
    if (capacity < 1 || capacity > max) {
      throw RangeError.range(capacity, 1, max, 'capacity');
    }
    final file = files
        .whereType<Map>()
        .where((file) => file['path'] == module)
        .singleOrNull;
    final blob = file?['blob'];
    final ref = blob is Map ? blob['ref'] : null;
    final cid = ref is Map ? ref[r'$link'] : null;
    if (cid is! String || !RegExp(r'^bafkrei[a-z2-7]{52}$').hasMatch(cid)) {
      throw const FormatException(
        'Missing or invalid release world module CID',
      );
    }
    return {'blob': cid, 'tickHz': ticks};
  }
}
