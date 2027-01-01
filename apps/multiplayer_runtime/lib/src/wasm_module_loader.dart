import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:devolve_publishing/devolve_publishing.dart'
    show
        buildCollection,
        catalogCollection,
        fileCid,
        manifestKey,
        parseBuildUri,
        physicsDescriptor,
        validRecordCid,
        validateWorker,
        workerHttpGrants,
        validDid,
        isGameKey;
import 'package:devolve_publishing/wasm_abi.dart' show wasmMaxModuleBytes;
import 'package:devolve_realtime/devolve_realtime.dart';

import 'common.dart';

/// Resolves and caches published `.wasm` modules from a publisher's ATProto PDS
/// for `template: 'wasm'` worlds.
///
/// Resolution order:
/// 1. Inline `config['module']` (base64) — local dev & tests.
/// 2. `config['blob']` (CID) + `publisher` (from `config['publisher']` or the
///    `at://<publisher>/...` authority in `config['game']`), fetched via
///    `/xrpc/com.atproto.sync.getBlob` and cached in an in-memory LRU map.
class PdsWasmModuleLoader {
  static const int maxPhysicsSceneBytes = PhysicsScene.maxSceneBytes;

  PdsWasmModuleLoader({
    HttpClient? httpClient,
    String defaultPdsOrigin = 'https://pds.devolve.gg',
    String plcDirectoryUrl = 'https://plc.directory',
    bool allowPrivateNetwork = false,
    this.allowInlineModules = false,
    this.verifyManifest = true,
    this.isDidBlocked,
    this.maxCacheEntries = 64,
    this.maxModuleBytes = wasmMaxModuleBytes,
  }) : _http =
           httpClient ??
           buildSafeHttpClient(allowPrivateNetwork: allowPrivateNetwork),
       _ownsHttp = httpClient == null,
       _defaultPdsOrigin = defaultPdsOrigin.replaceFirst(RegExp(r'/$'), ''),
       _plcDirectoryUrl = plcDirectoryUrl.replaceFirst(RegExp(r'/$'), ''),
       _allowPrivateNetwork = allowPrivateNetwork;

  final HttpClient _http;
  final bool _ownsHttp;
  final String _defaultPdsOrigin;
  final String _plcDirectoryUrl;
  final bool _allowPrivateNetwork;
  final bool allowInlineModules;
  final bool verifyManifest;
  final bool Function(String did)? isDidBlocked;
  final int maxCacheEntries;
  final int maxModuleBytes;

  final _cache = LinkedHashMap<String, Uint8List>();
  final _inFlight = <String, Future<Uint8List>>{};

  int get cacheSize => _cache.length;

  Future<List<int>> load(Map<String, dynamic> config) async =>
      (await loadVerified(config)).bytes;

  Future<VerifiedRoomModule> loadVerified(Map<String, dynamic> config) async {
    final inline = config['module'];
    if (inline is String && inline.isNotEmpty) {
      if (!allowInlineModules) {
        throw const FormatException('Inline Wasm modules are disabled');
      }
      return (
        bytes: decodeModule(inline),
        rules: <Map<String, dynamic>>[],
        scope: null,
        roomWorker: null,
      );
    }
    final blobCid = config['blob'];
    if (blobCid is! String || blobCid.isEmpty) {
      throw const FormatException('Wasm world config must specify "blob" CID');
    }
    final publisher = _publisherDid(config);
    if (publisher == null) {
      throw const FormatException(
        'Wasm world config must specify "publisher" DID or "game" AT-URI',
      );
    }
    _requireAllowed(publisher);
    final source = verifyManifest
        ? await _verifyBlobInPublishedBuild(config, publisher, blobCid)
        : (
            did: publisher,
            pds: await _pds(publisher),
            rules: <Map<String, dynamic>>[],
            scope: null,
            roomWorker: null,
          );
    final expectedSha256 = config['sha256'] as String?;
    final cacheKey = '${source.did}/$blobCid';
    final cached = _cache.remove(cacheKey);
    if (cached != null) {
      _verifySha256(cached, expectedSha256);
      _cache[cacheKey] = cached; // refresh LRU order only after verification
      return (
        bytes: cached,
        rules: source.rules,
        scope: source.scope,
        roomWorker: source.roomWorker,
      );
    }

    final bytes = await _loadCachedBlob(
      pds: source.pds,
      did: source.did,
      blobCid: blobCid,
      maxBytes: maxModuleBytes,
    );
    _verifySha256(bytes, expectedSha256);
    return (
      bytes: bytes,
      rules: source.rules,
      scope: source.scope,
      roomWorker: source.roomWorker,
    );
  }

  Future<Uint8List> _loadCachedBlob({
    required Uri pds,
    required String did,
    required String blobCid,
    required int maxBytes,
  }) async {
    final cacheKey = '$did/$blobCid';
    final cached = _cache.remove(cacheKey);
    if (cached != null) {
      if (cached.length > maxBytes) {
        throw FormatException('Release blob exceeds $maxBytes byte limit');
      }
      _cache[cacheKey] = cached;
      return cached;
    }

    return _inFlight.putIfAbsent(cacheKey, () async {
      try {
        final fetched = await _fetchBlob(pds, did, blobCid, maxBytes: maxBytes);
        final actualCid = fileCid(fetched);
        if (actualCid != blobCid) {
          throw const FormatException('Blob CID mismatch');
        }
        _cache[cacheKey] = fetched;
        while (_cache.length > maxCacheEntries) {
          _cache.remove(_cache.keys.first);
        }
        return fetched;
      } finally {
        _inFlight.remove(cacheKey);
      }
    });
  }

  /// Resolves and parses a `.dphys` [PhysicsScene] referenced by [source]
  /// (either a publisher build asset or a player PDS blob when allowed by
  /// `allowCustomScenes`). Cached by `(did, cid)` in memory.
  Future<PhysicsScene> loadPhysicsScene({
    required ResolvedGameRelease release,
    required PhysicsSceneSource source,
  }) async {
    final Uint8List bytes;
    switch (source) {
      case AssetPhysicsScene(:final path):
        final cid = release.fileCids[path];
        if (cid == null) {
          throw WorldException(
            'invalid_config',
            'Physics scene "$path" is not in the published game build.',
          );
        }
        final storageDid = release.storageDid;
        final storagePds = release.storagePds;
        if (storageDid == null || storagePds == null) {
          throw const WorldException(
            'invalid_config',
            'Published game build storage location is missing.',
          );
        }
        try {
          _requireAllowed(storageDid);
          bytes = await _loadCachedBlob(
            pds: storagePds,
            did: storageDid,
            blobCid: cid,
            maxBytes: maxPhysicsSceneBytes,
          );
        } on FormatException catch (e) {
          throw WorldException('invalid_config', e.message);
        }
      case BlobPhysicsScene(:final did, :final cid):
        if (!(release.physics?.allowCustomScenes ?? false)) {
          throw const WorldException(
            'forbidden',
            'Custom player physics scenes are not enabled by this game release.',
          );
        }
        try {
          _requireAllowed(did);
          final pds = await _pds(did);
          bytes = await _loadCachedBlob(
            pds: pds,
            did: did,
            blobCid: cid,
            maxBytes: maxPhysicsSceneBytes,
          );
        } on FormatException catch (e) {
          throw WorldException('invalid_config', e.message);
        }
    }
    try {
      return PhysicsScene.fromBytes(bytes);
    } on FormatException catch (e) {
      throw WorldException(
        'invalid_config',
        'Invalid .dphys physics scene: ${e.message}',
      );
    }
  }

  /// Resolves the publisher's active `gg.devolve.game.catalog` →
  /// `gg.devolve.game.build` manifest for [gameUri] and returns its verified
  /// composable capabilities (`physics`, `room-worker`, and stock relay).
  /// Never trusts module, physics, or tick settings from a player's World record.
  Future<ResolvedGameRelease> resolveGameRelease(String gameUri) async {
    final loaded = await _fetchPublishedBuild(gameUri);
    final manifest = loaded.manifest;
    final services = manifest['services'];

    ResolvedPhysicsCapability? physicsCapability;
    final physics = manifest['physics'];
    if (services is List && services.contains('physics')) {
      final descriptor = physics is Map
          ? physicsDescriptor(physics)
          : const <String, dynamic>{'engine': 'reactphysics3d'};
      final rawCallers = descriptor['callers'];
      final callers = rawCallers is List && rawCallers.isNotEmpty
          ? Set<String>.from(rawCallers.whereType<String>())
          : const {'player', 'guest'};
      physicsCapability = ResolvedPhysicsCapability(
        engine: descriptor['engine'] as String,
        callers: callers,
        allowCustomScenes: descriptor['allowCustomScenes'] == true,
      );
    }

    return ResolvedGameRelease(
      scope: loaded.scope,
      physics: physicsCapability,
      roomWorker: _roomCapability(loaded),
      storageDid: loaded.storageDid,
      storagePds: loaded.storagePds,
      fileCids: _collectFileCids(manifest),
    );
  }

  static Map<String, String> _collectFileCids(Map manifest) {
    final files = manifest['files'];
    if (files is! List) return const {};
    final map = <String, String>{};
    for (final entry in files) {
      if (entry is! Map) continue;
      final path = entry['path'];
      if (path is! String || path.isEmpty) continue;
      final blob = entry['blob'];
      final ref = blob is Map ? blob['ref'] : null;
      String? cid;
      if (ref is Map && ref[r'$link'] is String) {
        cid = ref[r'$link'] as String;
      } else if (blob is Map && blob[r'$link'] is String) {
        cid = blob[r'$link'] as String;
      } else if (entry['cid'] is String) {
        cid = entry['cid'] as String;
      }
      if (cid != null && cid.isNotEmpty) {
        map[path] = cid;
      }
    }
    return Map<String, String>.unmodifiable(map);
  }

  Future<_FetchedBuild> _fetchPublishedBuild(
    String gameUri, {
    String? expectedPublisher,
  }) async {
    if (!gameUri.startsWith('at://')) {
      throw const FormatException(
        'Wasm world config must specify a published "game" AT-URI',
      );
    }
    final parts = gameUri.substring('at://'.length).split('/');
    if (parts.length != 3 ||
        (expectedPublisher != null && parts[0] != expectedPublisher) ||
        parts[1] != catalogCollection ||
        parts[2].isEmpty) {
      throw const FormatException(
        'Wasm game AT-URI must target publisher gg.devolve.game.catalog',
      );
    }
    final publisher = parts[0];
    _requireAllowed(publisher);
    final publisherOrigin = await _resolvePdsOrigin(publisher);
    final catalogPds = Uri.parse(publisherOrigin ?? _defaultPdsOrigin);
    validateOutboundUri(catalogPds, allowPrivateNetwork: _allowPrivateNetwork);
    final listing = await _getJsonRecord(
      catalogPds,
      publisher,
      catalogCollection,
      parts[2],
    );
    final listingValue = listing?['value'] as Map?;
    final buildRef = listingValue?['build'] ?? listingValue?['release'];
    final uri = buildRef is Map ? buildRef['uri'] : buildRef;
    final expected = buildRef is Map ? buildRef['cid'] : null;
    final target = parseBuildUri(uri);
    final storageDid = target?.did ?? publisher;
    final buildKey = target?.key;
    if (buildKey == null ||
        buildKey.isEmpty ||
        buildKey.contains('/') ||
        (expected != null && !validRecordCid(expected)) ||
        (storageDid != publisher && expected == null)) {
      throw const FormatException(
        'Published game listing has an invalid build reference.',
      );
    }
    _requireAllowed(storageDid);
    final storagePds = storageDid == publisher
        ? catalogPds
        : await _pds(storageDid, requireResolution: true);
    final build = await _getJsonRecord(
      storagePds,
      storageDid,
      buildCollection,
      buildKey,
    );
    if (expected != null &&
        (build?['cid'] != expected || build?['uri'] != uri)) {
      throw const FormatException('Published game build CID or URI mismatch.');
    }
    if (build == null || build['value'] is! Map) {
      throw const FormatException('Published game build not found.');
    }
    return (
      publisher: publisher,
      catalogRkey: parts[2],
      gameUri: gameUri,
      scope: 'g/$publisher/${parts[2]}',
      publisherOrigin: publisherOrigin,
      listing: listing,
      listingValue: listingValue,
      expectedCid: expected as String?,
      storageDid: storageDid,
      storagePds: storagePds,
      buildKey: buildKey,
      manifest: Map<String, dynamic>.from(build['value'] as Map),
    );
  }

  ResolvedRoomWorkerCapability? _roomCapability(_FetchedBuild loaded) {
    final manifest = loaded.manifest;
    final services = manifest['services'];
    final worker = manifest['worker'];
    final hasRoomWorker =
        services is List &&
        services.contains('stateful-worker') &&
        worker is Map;
    if (hasRoomWorker) {
      final modulePath = worker['module'];
      final room = worker['world'];
      if (modulePath is! String ||
          modulePath.isEmpty ||
          room is! Map ||
          room['tickHz'] is! int ||
          room['capacity'] is! int) {
        throw const FormatException(
          'Published release declares stateful-worker with an invalid worker manifest.',
        );
      }
      final moduleCid = _cidForFilePath(manifest, modulePath);
      if (moduleCid == null) {
        throw const FormatException(
          'Published release worker module path is missing from build files.',
        );
      }
      final tickHz = (room['tickHz'] as int).clamp(0, 60);
      final maxCapacity = (room['capacity'] as int).clamp(1, 64);
      final rawCallers = room['callers'];
      if (rawCallers is! List ||
          rawCallers.isEmpty ||
          rawCallers.any(
            (caller) =>
                !{'player', 'guest', 'publisher'}.contains(caller) &&
                !validDid(caller),
          )) {
        throw const FormatException(
          'Published room worker has invalid callers.',
        );
      }
      final rules = _httpRulesForBuild(loaded, moduleCid);
      return ResolvedRoomWorkerCapability(
        moduleCid: moduleCid,
        alternateModuleCids: {
          if (worker['modules'] case final List paths)
            for (final path in paths.whereType<String>())
              if (_cidForFilePath(manifest, path) case final cid?) cid,
        },
        tickHz: tickHz,
        maxCapacity: maxCapacity,
        callers: Set<String>.from(rawCallers),
        rules: rules,
      );
    }
    return null;
  }

  List<Map<String, dynamic>> _httpRulesForBuild(
    _FetchedBuild loaded,
    String blobCid,
  ) {
    final worker = loaded.manifest['worker'];
    if (worker is! Map || !worker.containsKey('http')) {
      return const <Map<String, dynamic>>[];
    }
    if (!validDid(loaded.publisher) ||
        loaded.listingValue?[r'$type'] != catalogCollection ||
        loaded.publisherOrigin == null ||
        loaded.expectedCid == null ||
        !isGameKey(loaded.catalogRkey) ||
        manifestKey(loaded.manifest) != loaded.buildKey ||
        loaded.listing?['uri'] != loaded.gameUri) {
      throw const FormatException('HTTP requires a pinned publisher release.');
    }
    return workerHttpGrants(
      loaded.manifest,
    ).where((r) => r['moduleCid'] == blobCid).toList();
  }

  static String? _cidForFilePath(Map manifest, String filePath) {
    final files = manifest['files'];
    if (files is! List) return null;
    for (final entry in files) {
      if (entry is! Map || entry['path'] != filePath) continue;
      final blob = entry['blob'];
      final ref = blob is Map ? blob['ref'] : null;
      if (ref is Map && ref[r'$link'] is String) {
        return ref[r'$link'] as String;
      }
      if (blob is Map && blob[r'$link'] is String) {
        return blob[r'$link'] as String;
      }
      if (entry['cid'] is String) {
        return entry['cid'] as String;
      }
    }
    return null;
  }

  /// Verifies that [blobCid] is declared as a Wasm worker in the game
  /// publisher's `gg.devolve.game.catalog` → `gg.devolve.game.build` manifest,
  /// preventing cross-game authority PDS escalation and arbitrary unpublished
  /// Wasm execution.
  Future<
    ({
      String did,
      Uri pds,
      List<Map<String, dynamic>> rules,
      String? scope,
      ResolvedRoomWorkerCapability? roomWorker,
    })
  >
  _verifyBlobInPublishedBuild(
    Map<String, dynamic> config,
    String publisher,
    String blobCid,
  ) async {
    final game = config['game'];
    if (game is! String) {
      throw const FormatException(
        'Wasm world config must specify a published "game" AT-URI',
      );
    }
    final loaded = await _fetchPublishedBuild(
      game,
      expectedPublisher: publisher,
    );
    if (!_workerManifestContainsCid(loaded.manifest, blobCid)) {
      throw const FormatException(
        'Wasm blob CID is not declared in the published game build worker manifest',
      );
    }
    final roomWorker = _roomCapability(loaded);
    if (roomWorker != null && !roomWorker.includesModule(blobCid)) {
      throw const FormatException(
        'Wasm blob CID is not the published room worker.',
      );
    }
    final rules = roomWorker != null && roomWorker.moduleCid == blobCid
        ? roomWorker.rules
        : _httpRulesForBuild(loaded, blobCid);
    return (
      did: loaded.storageDid,
      pds: loaded.storagePds,
      rules: rules,
      scope: rules.isEmpty ? null : loaded.scope,
      roomWorker: roomWorker,
    );
  }

  /// Validates modules from an immutable public build for preview readiness.
  Future<void> validateRelease(
    String did,
    String key,
    String cid,
    Future<void> Function(Uint8List bytes, String profile) validate,
  ) async {
    final uri = 'at://$did/$buildCollection/$key';
    if (parseBuildUri(uri) == null || !validRecordCid(cid)) {
      throw const FormatException('Invalid build reference.');
    }
    _requireAllowed(did);
    final pds = await _pds(did, requireResolution: true);
    final row = await _getJsonRecord(pds, did, buildCollection, key);
    if (row == null || row['uri'] != uri || row['cid'] != cid) {
      throw const FormatException('Build CID or URI mismatch.');
    }
    final manifest = Map<String, dynamic>.from(row['value'] as Map);
    if (manifestKey(manifest) != key) {
      throw const FormatException('Invalid build manifest.');
    }
    final worker = manifest['worker'] as Map<String, dynamic>?;
    if (worker == null) return;
    final files = {
      for (final row in manifest['files'] as List)
        row['path']: row['blob']['ref'][r'$link'] as String,
    };
    final modules = <(String, String)>{
      if (worker['world'] != null) ...[
        (worker['module'] as String, 'standard'),
        for (final module in worker['modules'] as List? ?? const [])
          (module as String, 'standard'),
      ],
    };
    for (final (path, profile) in modules) {
      final link = files[path]!;
      final bytes = await _fetchBlob(pds, did, link);
      if (fileCid(bytes) != link) {
        throw const FormatException('Wasm blob CID mismatch.');
      }
      validateWorker(bytes);
      await validate(bytes, profile);
    }
  }

  void _requireAllowed(String did) {
    if (isDidBlocked?.call(did) ?? false) {
      throw const FormatException('Wasm repository is blocked.');
    }
  }

  Future<Uri> _pds(String did, {bool requireResolution = false}) async {
    final origin = await _resolvePdsOrigin(did);
    if (origin == null && requireResolution) {
      throw const FormatException(
        'Could not resolve the build repository PDS.',
      );
    }
    final pds = Uri.parse(origin ?? _defaultPdsOrigin);
    validateOutboundUri(pds, allowPrivateNetwork: _allowPrivateNetwork);
    return pds;
  }

  /// Resolves the Wasm module path(s) declared in `build['worker']`
  /// (`module` and `modules`, per `lexicons/gg.devolve.game.build.json`)
  /// against `build['files']` so only declared worker modules — never static
  /// asset files — can be executed.
  static bool _workerManifestContainsCid(Map build, String cid) {
    final worker = build['worker'];
    if (worker is! Map) return false;
    final allowedPaths = <String>{
      if (worker['module'] is String && (worker['module'] as String).isNotEmpty)
        worker['module'] as String,
      if (worker['modules'] case final List paths) ...paths.whereType<String>(),
    };
    if (allowedPaths.isEmpty) return false;
    final files = build['files'];
    if (files is! List) return false;
    for (final entry in files) {
      if (entry is! Map) continue;
      final path = entry['path'];
      if (path is! String || !allowedPaths.contains(path)) continue;
      final blob = entry['blob'];
      // A legacy alias must never override the CID bound by manifestKey.
      final ref = blob is Map ? blob['ref'] : null;
      if (ref is Map) {
        if (ref[r'$link'] == cid) return true;
      } else if (blob is Map && blob.containsKey(r'$link')) {
        if (blob[r'$link'] == cid) return true;
      } else if (entry['cid'] == cid) {
        return true;
      }
    }
    return false;
  }

  Future<Map<String, dynamic>?> _getJsonRecord(
    Uri pdsUri,
    String repo,
    String collection,
    String rkey,
  ) async {
    final uri = pdsUri.replace(
      path: '/xrpc/com.atproto.repo.getRecord',
      queryParameters: {'repo': repo, 'collection': collection, 'rkey': rkey},
    );
    final response = await boundedPublicGet(
      _http,
      uri,
      allowPrivateNetwork: _allowPrivateNetwork,
      maxBytes: 256 * 1024,
    );
    final bytes = response.bytes;
    if (bytes == null) return null;
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is Map && decoded['value'] is Map) {
      return Map<String, dynamic>.from(decoded);
    }
    return null;
  }

  void close() {
    if (_ownsHttp) _http.close(force: true);
  }

  static String? _publisherDid(Map<String, dynamic> config) {
    final direct = config['publisher'];
    if (direct is String && direct.startsWith('did:')) return direct;
    final game = config['game'];
    if (game is String && game.startsWith('at://')) {
      final rest = game.substring('at://'.length);
      final slash = rest.indexOf('/');
      final did = slash == -1 ? rest : rest.substring(0, slash);
      if (did.startsWith('did:')) return did;
    }
    return null;
  }

  static void _verifySha256(Uint8List bytes, String? expected) {
    if (expected == null || expected.isEmpty) return;
    final actual = crypto.sha256.convert(bytes).toString();
    if (actual != expected.toLowerCase()) {
      throw const FormatException('Wasm blob SHA-256 mismatch');
    }
  }

  Future<Uint8List> _fetchBlob(
    Uri pdsUri,
    String did,
    String cid, {
    int? maxBytes,
  }) async {
    final limit = maxBytes ?? maxModuleBytes;
    final uri = pdsUri.replace(
      path: '/xrpc/com.atproto.sync.getBlob',
      queryParameters: {'did': did, 'cid': cid},
    );
    final response = await boundedPublicGet(
      _http,
      uri,
      allowPrivateNetwork: _allowPrivateNetwork,
      maxBytes: limit,
      timeout: const Duration(seconds: 10),
    );
    if (response.status != 200) {
      throw FormatException(
        'Failed to fetch release blob $cid from ${pdsUri.origin} (${response.status})',
      );
    }
    final bytes = response.bytes;
    if (bytes == null) {
      throw FormatException('Release blob exceeds $limit byte limit');
    }
    if (bytes.isEmpty) {
      throw const FormatException('Release blob is empty');
    }
    return bytes;
  }

  Future<String?> _resolvePdsOrigin(String did) => resolvePdsOrigin(
    _http,
    did,
    plcDirectoryUrl: _plcDirectoryUrl,
    allowPrivateNetwork: _allowPrivateNetwork,
  );
}

typedef VerifiedRoomModule = ({
  List<int> bytes,
  List<Map<String, dynamic>> rules,
  String? scope,
  ResolvedRoomWorkerCapability? roomWorker,
});

/// Verified managed 3D physics capability declared by a game release.
final class ResolvedPhysicsCapability {
  const ResolvedPhysicsCapability({
    this.engine = 'reactphysics3d',
    this.callers = const {'player', 'guest'},
    this.allowCustomScenes = false,
  });

  final String engine;
  final Set<String>? callers;
  final bool allowCustomScenes;
}

/// Verified custom WebAssembly room-worker capability declared by a game release.
final class ResolvedRoomWorkerCapability {
  const ResolvedRoomWorkerCapability({
    required this.moduleCid,
    required this.tickHz,
    required this.maxCapacity,
    this.alternateModuleCids = const {},
    this.callers,
    this.rules = const [],
  });

  final String moduleCid;
  final Set<String> alternateModuleCids;
  final int tickHz;
  final int maxCapacity;
  final Set<String>? callers;
  final List<Map<String, dynamic>> rules;

  bool includesModule(String cid) =>
      cid == moduleCid || alternateModuleCids.contains(cid);
}

/// Verified composable release capabilities used by `WorldModuleRouter`.
///
/// A single game release can declare stock Relay (always available when
/// Realtime is enabled), managed 3D [physics], and/or a custom WebAssembly
/// [roomWorker] simultaneously.
final class ResolvedGameRelease {
  const ResolvedGameRelease({
    required this.scope,
    this.physics,
    this.roomWorker,
    this.storageDid,
    this.storagePds,
    this.fileCids = const {},
  });

  final String scope;
  final ResolvedPhysicsCapability? physics;
  final ResolvedRoomWorkerCapability? roomWorker;
  final String? storageDid;
  final Uri? storagePds;
  final Map<String, String> fileCids;

  bool get hasPhysics => physics != null;
  bool get hasRoomWorker => roomWorker != null;
}

typedef _FetchedBuild = ({
  String publisher,
  String catalogRkey,
  String gameUri,
  String scope,
  String? publisherOrigin,
  Map<String, dynamic>? listing,
  Map? listingValue,
  String? expectedCid,
  String storageDid,
  Uri storagePds,
  String buildKey,
  Map<String, dynamic> manifest,
});
