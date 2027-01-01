import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:devolve_atproto/devolve_atproto.dart' show fileCid;

import '../authority_records.dart' show isReservedCollection;
import '../wasm_abi.dart' show wasmMaxModuleBytes;
import 'catalog.dart'
    show
        HubImage,
        catalogCollection,
        isGameKey,
        maxIconBytes,
        maxScreenshotBytes,
        maxScreenshots,
        maxTags;
import 'release_wasm.dart';
import 'worker_http.dart';
import 'secret_scanner.dart';

export 'package:devolve_atproto/devolve_atproto.dart'
    show fileCid, fileCidFromDigest;

typedef Json = Map<String, dynamic>;

const buildCollection = 'gg.devolve.game.build';
const publisherOAuthScope =
    'atproto repo:gg.devolve.game.catalog repo:gg.devolve.game.build?action=create repo:gg.devolve.world blob:*/*';
const defaultGateway = 'https://games.example.com';
const blueskyMaxBlobBytes = 50 * 1024 * 1024;
const maxFile = 256 * 1024 * 1024;
const maxBuild = 512 * 1024 * 1024;
const maxWorker = wasmMaxModuleBytes;
const maxFiles = 256;
const maxManifest = 80 * 1024;

final buildKey = RegExp(r'^[0-9a-f]{32}$');
final _recordCid = RegExp(r'^bafyre[i][a-z2-7]{52}$');
final _blobCid = RegExp(r'^bafkrei[a-z2-7]{52}$');
final _plc = RegExp(r'^did:plc:[a-z2-7]{24}$');
final _web = RegExp(
  r'^did:web:(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*$',
);
final _internal = RegExp(
  r'\.(local|localhost|internal|arpa|onion|test|invalid)$',
);
final _pathSegment = RegExp(r'^[a-zA-Z0-9_~-][a-zA-Z0-9_~. -]*$');
final _html = RegExp(r'\.html?$', caseSensitive: false);
final _ignored = RegExp(r'\.(map|deps)$', caseSensitive: false);
final _private = RegExp(
  r'(^|/)(node_modules|pubspec\.yaml|package\.json|Dockerfile|server\.dart|credentials\.json|id_rsa|id_ed25519|service[-_]?account[^/]*\.json)(/|$)|(?:jwk[s]?\.json|\.(?:pem|key|p12|pfx|db|sqlite|sqlite3|env|dart))$',
  caseSensitive: false,
);
final _nsid = RegExp(
  r'^(?:[a-z][a-z0-9-]{0,61}\.){2,}[A-Za-z][A-Za-z0-9]{0,62}$',
);
final _method = RegExp(r'^[a-z][a-zA-Z0-9_]{0,47}$');
bool _reservedOperation(String name) => switch (name) {
  'constructor' ||
  'hasOwnProperty' ||
  'isPrototypeOf' ||
  'propertyIsEnumerable' ||
  'toLocaleString' ||
  'toString' ||
  'valueOf' => true,
  _ => false,
};

bool validDid(Object? did) =>
    did is String &&
    (_plc.hasMatch(did) ||
        (_web.hasMatch(did) && did.length <= 261 && !_internal.hasMatch(did)));
bool validNsid(Object? value) =>
    value is String && value.length <= 317 && _nsid.hasMatch(value);

bool validRecordCid(Object? cid) => cid is String && _recordCid.hasMatch(cid);
bool validBlobCid(Object? cid) => cid is String && _blobCid.hasMatch(cid);
bool validOperationName(String name) =>
    _method.hasMatch(name) && !_reservedOperation(name);
bool pathOK(Object? name) =>
    name is String &&
    name.length <= 220 &&
    name
        .split('/')
        .every(
          (part) =>
              _pathSegment.hasMatch(part) &&
              !part.endsWith('.') &&
              !part.endsWith(' '),
        );
String hashSecret(String value) =>
    sha256.convert(utf8.encode(value)).toString();
String hashJson(Object? value) => hashSecret(jsonEncode(value));
Json object(Object? value) {
  if (value is! Json) throw const FormatException('Expected a JSON object.');
  return value;
}

List<String> stringList(Object? raw, int count) {
  if (raw is! List ||
      raw.length > count ||
      raw.any((value) => value is! String) ||
      raw.toSet().length != raw.length) {
    throw const FormatException('Expected a list of distinct strings.');
  }
  return raw.cast<String>().toList()..sort();
}

List<String> services(Object? value) {
  final list = stringList(value, 3);
  if (list.any(
    (value) =>
        !{'stateless-worker', 'stateful-worker', 'physics'}.contains(value),
  )) {
    throw const FormatException(
      'Unsupported game services. Allowed: physics, stateless-worker, stateful-worker.',
    );
  }
  return list;
}

Json physicsDescriptor(Object? raw) {
  final value = object(raw);
  final engine = value['engine'];
  if (value.keys.any(
        (k) => !{'engine', 'callers', 'allowCustomScenes'}.contains(k),
      ) ||
      engine != 'reactphysics3d') {
    throw const FormatException('Invalid physics descriptor in devolve.json.');
  }
  List<String>? callers;
  if (value.containsKey('callers')) {
    final parsed = stringList(value['callers'], 32);
    if (parsed.isEmpty ||
        parsed.any(
          (caller) =>
              !{'player', 'publisher', 'guest'}.contains(caller) &&
              !validDid(caller),
        )) {
      throw const FormatException(
        'Invalid physics callers in devolve.json.',
      );
    }
    callers = parsed;
  }
  bool? allowCustomScenes;
  if (value.containsKey('allowCustomScenes')) {
    final rawAllow = value['allowCustomScenes'];
    if (rawAllow is! bool) {
      throw const FormatException(
        'Invalid physics allowCustomScenes in devolve.json.',
      );
    }
    allowCustomScenes = rawAllow;
  }
  return {
    'engine': engine,
    'callers': ?callers,
    'allowCustomScenes': ?allowCustomScenes,
  };
}

bool _collection(Object? value, int limit) =>
    value is String &&
    value.length <= limit &&
    _nsid.hasMatch(value) &&
    !isReservedCollection(value);

/// Public player collections declared by a release for writes and guest migration.
List<String> playerRecordCollections(Json descriptor) {
  if (!descriptor.containsKey('playerCollections')) return const [];
  final names = stringList(descriptor['playerCollections'], 32);
  if (names.any((name) => !_collection(name, 317))) {
    throw const FormatException('Invalid player record collection.');
  }
  return names;
}

Json agentDescriptor(Object? raw) {
  final value = object(raw);
  final label = value['label'],
      instructions = value['instructions'],
      collection = value['collection'];
  final types = stringList(value['blobTypes'], 12);
  final mime = RegExp(r'^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$');
  if (value.keys.any(
        (key) =>
            !{'label', 'instructions', 'collection', 'blobTypes'}.contains(key),
      ) ||
      label is! String ||
      label.trim().isEmpty ||
      label.length > 64 ||
      !pathOK(instructions) ||
      !RegExp(
        r'\.(md|txt)$',
        caseSensitive: false,
      ).hasMatch(instructions as String) ||
      !_collection(collection, 317) ||
      types.any((type) => type.length > 80 || !mime.hasMatch(type))) {
    throw const FormatException('Invalid agent action in devolve.json.');
  }
  return {
    'label': label.trim(),
    'instructions': instructions,
    'collection': collection,
    'blobTypes': types,
  };
}

const _createRecordPrefix = 'repo.create:';

String? _writeCollection(String capability) {
  if (!capability.startsWith(_createRecordPrefix)) return null;
  final collection = capability.substring(_createRecordPrefix.length);
  return _collection(collection, 240) ? collection : null;
}

List<String> releaseCollections(Json? worker) {
  if (worker == null) return [];
  final operations = object(worker['operations']);
  return {
    for (final policy in operations.values)
      for (final capability in object(policy)['capabilities'] as List)
        ?_writeCollection(capability as String),
  }.toList()..sort();
}

bool _capability(String value) =>
    {
      'state.read',
      'state.write',
      'match.create',
      'match.transition',
    }.contains(value) ||
    RegExp(r'^provider:[a-z][a-z0-9_]{0,39}$').hasMatch(value) ||
    _writeCollection(value) != null;

Json workerDescriptor(Object? raw) {
  final value = object(raw);
  Never fail(String message) => throw FormatException(message);
  if (value['operations'] is! Json) {
    fail('worker.operations in devolve.json must be a JSON object.');
  }
  final operations = value['operations'] as Json;
  bool module(Object? path) =>
      pathOK(path) && (path as String).endsWith('.wasm');
  const allowedKeys = {
    'abi',
    'http',
    'module',
    'modules',
    'operations',
    'world',
  };
  for (final key in value.keys) {
    if (!allowedKeys.contains(key)) {
      if (key == 'room') {
        fail(
          'Unknown field "worker.room" in devolve.json. Rename "room" to "world".',
        );
      }
      fail(
        'Unknown field "worker.$key" in devolve.json. Allowed fields: ${allowedKeys.toList()..sort()}.',
      );
    }
  }
  if (!module(value['module'])) {
    fail('worker.module in devolve.json must be a valid .wasm file path.');
  }
  final expectedAbi = value.containsKey('http') ? 2 : 1;
  if (value['abi'] != expectedAbi) {
    fail(
      'worker.abi in devolve.json must be $expectedAbi'
      '${expectedAbi == 2 ? ' when worker.http is configured.' : '.'}',
    );
  }
  if (value.containsKey('http') && !value.containsKey('world')) {
    fail('worker.http in devolve.json requires worker.world.');
  }
  final otherModules = value['modules'];
  if (otherModules != null) {
    if (!value.containsKey('world')) {
      fail('worker.modules in devolve.json requires worker.world.');
    }
    if (otherModules is! List ||
        otherModules.isEmpty ||
        otherModules.length > 7 ||
        otherModules.any((name) => !module(name)) ||
        otherModules.toSet().length != otherModules.length ||
        otherModules.contains(value['module'])) {
      fail(
        'worker.modules in devolve.json must be 1 to 7 distinct .wasm paths excluding worker.module.',
      );
    }
  }
  if (operations.isEmpty && !value.containsKey('world')) {
    fail(
      'worker in devolve.json must declare at least one entry in worker.operations or a worker.world policy.',
    );
  }
  if (operations.length > 32) {
    fail('worker.operations in devolve.json allows at most 32 operations.');
  }
  final ordered = <String, dynamic>{};
  for (final name in operations.keys.toList()..sort()) {
    if (!validOperationName(name)) {
      fail('Invalid operation name "$name" in worker.operations.');
    }
    final policy = object(operations[name]);
    for (final key in policy.keys) {
      if (!{'callers', 'capabilities'}.contains(key)) {
        fail(
          'Unknown field "$key" in worker.operations.$name. Allowed fields: callers, capabilities.',
        );
      }
    }
    final callers = stringList(policy['callers'], 32),
        caps = stringList(policy['capabilities'], 8);
    if (callers.isEmpty) {
      fail('worker.operations.$name.callers must not be empty.');
    }
    for (final caller in callers) {
      if (!{
            'public',
            'player',
            'publisher',
            'participant',
            'guest',
          }.contains(caller) &&
          !validDid(caller)) {
        fail(
          'Invalid caller "$caller" in worker.operations.$name.callers. '
          'Use public, player, publisher, participant, guest, or a DID.',
        );
      }
    }
    for (final cap in caps) {
      if (!_capability(cap)) {
        fail('Invalid capability "$cap" in worker.operations.$name.');
      }
    }
    if (caps.any((cap) => cap.startsWith('match.')) &&
        (caps.length != 1 || callers.contains('public'))) {
      fail(
        'Match capabilities in worker.operations.$name cannot be combined with other capabilities or public callers.',
      );
    }
    ordered[name] = {'callers': callers, 'capabilities': caps};
  }
  Json? worldPolicy;
  if (value.containsKey('world')) {
    final policy = object(value['world']);
    const worldKeys = {'callers', 'tickHz', 'capacity'};
    for (final key in policy.keys) {
      if (!worldKeys.contains(key)) {
        fail(
          'Unknown field "worker.world.$key" in devolve.json. Allowed fields: callers, capacity, tickHz.',
        );
      }
    }
    final callers = stringList(policy['callers'], 32);
    final tickHz = policy['tickHz'], capacity = policy['capacity'];
    if (callers.isEmpty) {
      fail('worker.world.callers must not be empty.');
    }
    for (final caller in callers) {
      if (!{'player', 'publisher', 'guest'}.contains(caller) &&
          !validDid(caller)) {
        fail(
          'Invalid caller "$caller" in worker.world.callers. '
          'Use player, publisher, guest, or a DID.',
        );
      }
    }
    if (tickHz is! int || tickHz < 0 || tickHz > 60) {
      fail('worker.world.tickHz must be an integer between 0 and 60.');
    }
    if (capacity is! int || capacity < 1 || capacity > 64) {
      fail('worker.world.capacity must be an integer between 1 and 64.');
    }
    worldPolicy = {'callers': callers, 'tickHz': tickHz, 'capacity': capacity};
  }
  final normalized = <String, dynamic>{
    'module': value['module'],
    if (otherModules is List)
      'modules': List<String>.from(otherModules)..sort(),
    'abi': value['abi'],
    if (value.containsKey('http'))
      'http': workerHttpRules(value['http'], {
        value['module'] as String,
        if (otherModules is List) ...otherModules.cast<String>(),
      }),
    'operations': ordered,
    'world': ?worldPolicy,
  };
  return normalized;
}

({String did, String key})? parseBuildUri(Object? uri) {
  if (uri is! String || !uri.startsWith('at://')) return null;
  final parts = uri.substring(5).split('/');
  if (parts.length != 3 ||
      !validDid(parts[0]) ||
      parts[1] != buildCollection ||
      !buildKey.hasMatch(parts[2])) {
    return null;
  }
  return (did: parts[0], key: parts[2]);
}

bool isBlueskyPds(Uri pds) {
  final host = pds.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  return [
    'bsky.network',
    'bsky.social',
  ].any((domain) => host == domain || host.endsWith('.$domain'));
}

const largeBlobGuidance =
    'Use devolve preview <folder> --upload-bundle-to <pds> to choose a server that accepts this file size. '
    'For a self-hosted PDS, raise PDS_BLOB_UPLOAD_LIMIT.';
bool validBlob(Json blob, {String? cid, int? size}) {
  final ref = blob['ref'];
  final link = ref is Json ? ref[r'$link'] : null;
  final length = blob['size'], mime = blob['mimeType'];
  return blob[r'$type'] == 'blob' &&
      validBlobCid(link) &&
      (cid == null || cid == link) &&
      length is int &&
      length >= 0 &&
      length <= maxFile &&
      (size == null || length == size) &&
      mime is String &&
      mime.length <= 128;
}

List<Json> _releaseFiles(Object? raw) {
  if (raw is! List || raw.isEmpty || raw.length > maxFiles) {
    throw const FormatException('Invalid build file list.');
  }
  final files = <Json>[];
  final paths = <String>{};
  var total = 0;
  for (final item in raw) {
    final file = object(item);
    final path = file['path'], blob = object(file['blob']);
    if (path is! String ||
        !pathOK(path) ||
        !paths.add(path) ||
        !validBlob(blob)) {
      throw const FormatException('Invalid release file.');
    }
    total += blob['size'] as int;
    files.add(file);
  }
  if (total > maxBuild) {
    throw const FormatException('Build exceeds the release size limit.');
  }
  return files;
}

// Keep the old release digest unchanged when hints are absent. Limit automatic
// network work and exclude the entry, which the shell always fetches itself.
Json? _startup(Json record, String entry, Map<String, int> sizes) {
  if (!record.containsKey('startup')) return null;
  final raw = object(record['startup']);
  const groups = ['critical', 'preload', 'deferred'];
  if (raw.isEmpty || raw.keys.any((key) => !groups.contains(key))) {
    throw const FormatException('Invalid startup groups.');
  }
  final seen = {entry};
  final result = <String, dynamic>{};
  var total = 0;
  for (final key in groups) {
    if (!raw.containsKey(key)) continue;
    final paths = stringList(raw[key], key == 'deferred' ? maxFiles : 8);
    for (final path in paths) {
      final size = sizes[path];
      if (size == null || !seen.add(path)) {
        throw FormatException('Unknown or duplicate startup path: $path');
      }
      if (key != 'deferred') total += size;
    }
    result[key] = paths;
  }
  if (total > 8 * 1024 * 1024) {
    throw const FormatException('Startup hints exceed 8 MiB.');
  }
  return result;
}

// JSON ordering is part of the platform's release-address contract.
String manifestKey(Json record) {
  if (record[r'$type'] != buildCollection ||
      record.containsKey('assets') ||
      !pathOK(record['entry']) ||
      !_html.hasMatch(record['entry'] as String) ||
      utf8.encode(jsonEncode(record)).length > maxManifest) {
    throw const FormatException('Invalid build manifest.');
  }
  final files = _releaseFiles(record['files']);
  final name = record['name'];
  if (record.containsKey('name') &&
      (name is! String || name.trim().isEmpty || utf8.encode(name).length > 64)) {
    throw const FormatException('Invalid build name.');
  }
  final playerCollections = playerRecordCollections(record);
  final serviceList = services(
    record.containsKey('services') ? record['services'] : const [],
  );
  final agent = record.containsKey('agent')
      ? agentDescriptor(record['agent'])
      : null;
  final worker = record.containsKey('worker')
      ? workerDescriptor(record['worker'])
      : null;
  final physics = record.containsKey('physics')
      ? physicsDescriptor(record['physics'])
      : null;
  if (serviceList.contains('stateless-worker') != (worker != null) ||
      serviceList.contains('stateful-worker') != (worker?['world'] != null) ||
      serviceList.contains('physics') != (physics != null)) {
    throw const FormatException('Invalid build services.');
  }
  final sizes = <String, int>{};
  final sorted = <List<dynamic>>[];
  for (final file in files) {
    final blob = object(file['blob']), path = file['path'] as String;
    final length = blob['size'] as int;
    sizes[path] = length;
    sorted.add([path, blob['ref'][r'$link'], length, blob['mimeType']]);
  }
  if (!sizes.containsKey(record['entry'])) {
    throw const FormatException('Missing game entry.');
  }
  if (agent != null &&
      ((sizes[agent['instructions']] ?? 0) < 1 ||
          sizes[agent['instructions']]! > 65536)) {
    throw const FormatException('Missing or invalid agent guide.');
  }
  if (worker != null) {
    for (final path in [
      worker['module'],
      ...(worker['modules'] as List? ?? const []),
    ].nonNulls) {
      final size = sizes[path] ?? 0;
      if (size < 8 || size > maxWorker) {
        throw const FormatException('Missing or invalid Wasm worker.');
      }
    }
  }
  if (worker?['http'] != null) {
    final modules = {
      worker!['module'],
      ...?worker['modules'] as List?,
    }..remove(null);
    final seen = <String>{};
    for (final file in files.where((f) => modules.contains(f['path']))) {
      if (!seen.add(file['blob']['ref'][r'$link'])) {
        throw const FormatException(
          'HTTP-enabled modules must have distinct blob CIDs.',
        );
      }
    }
  }
  sorted.sort(
    (left, right) => (left.first as String).compareTo(right.first as String),
  );
  final startup = _startup(record, record['entry'] as String, sizes);
  return hashJson([
    record['entry'],
    sorted,
    if (serviceList.isNotEmpty) serviceList,
    if (agent != null) {'agent': agent},
    if (worker != null) {'worker': worker},
    if (physics != null) {'physics': physics},
    if (playerCollections.isNotEmpty) {'playerCollections': playerCollections},
    if (name != null) {'name': name},
    if (startup != null) {'startup': startup},
  ]).substring(0, 32);
}

Uri gameUrl(Uri gateway, String kind, String did, String key) {
  if (!validDid(did) ||
      !(kind == 'g' && isGameKey(key) ||
          kind == 'b' && buildKey.hasMatch(key))) {
    throw const FormatException('Unsupported game address.');
  }
  return gateway.resolve(
    '/$kind/${_plc.hasMatch(did) ? did.substring(8) : did}/$key/',
  );
}

class ReleaseFile {
  const ReleaseFile(this.path, this.size, this.read);
  final String path;
  final int size;
  final Future<Uint8List> Function() read;
}

bool skipReleasePath(String path) =>
    path.split('/').any((part) => part.startsWith('.')) ||
    _ignored.hasMatch(path) ||
    {'_headers', '_redirects'}.contains(path);

void validateReleasePath(String path) {
  if (_private.hasMatch(path)) {
    throw FormatException(
      'Choose the built browser game folder. Unsupported project or private file $path.',
    );
  }
  if (!pathOK(path)) throw FormatException('Invalid release path $path.');
}

const _manifestAllowedKeys = {
  'format',
  'game',
  'entry',
  'startup',
  'services',
  'playerCollections',
  'worker',
  'physics',
  'agent',
  'name',
  'tagline',
  'description',
  'icon',
  'screenshots',
  'tags',
  'players',
  'version',
};

String _imageMimeType(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.png')) return 'image/png';
  if (lower.endsWith('.webp')) return 'image/webp';
  if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
  throw FormatException(
    'Image $path in devolve.json must be .png, .webp, or .jpg/.jpeg.',
  );
}

/// Optional top-level game listing metadata declared in `devolve.json`.
class ReleaseListingManifest {
  const ReleaseListingManifest({
    this.name,
    this.tagline,
    this.description,
    this.icon,
    this.iconPath,
    this.screenshots,
    this.screenshotPaths,
    this.tags,
    this.players,
    this.version,
  });

  final String? name;
  final String? tagline;
  final String? description;
  final HubImage? icon;
  final String? iconPath;
  final List<HubImage>? screenshots;
  final List<String>? screenshotPaths;
  final List<String>? tags;
  final ({int min, int max})? players;
  final String? version;

  bool get isEmpty =>
      name == null &&
      tagline == null &&
      description == null &&
      icon == null &&
      screenshots == null &&
      tags == null &&
      players == null &&
      version == null;

  Json report() => {
    if (name != null) 'name': name,
    if (tagline != null) 'tagline': tagline,
    if (description != null) 'description': description,
    if (iconPath != null) 'icon': iconPath,
    if (screenshotPaths != null) 'screenshots': screenshotPaths,
    if (tags != null) 'tags': tags,
    if (players != null) 'players': {'min': players!.min, 'max': players!.max},
    if (version != null) 'version': version,
  };
}

Future<ReleaseListingManifest?> _parseListingManifest(
  Json? metadata,
  Map<String, Uint8List> files,
) async {
  if (metadata == null) return null;

  String? name;
  if (metadata.containsKey('name')) {
    final raw = metadata['name'];
    if (raw is! String ||
        raw.trim().isEmpty ||
        utf8.encode(raw.trim()).length > 64) {
      throw const FormatException(
        'name in devolve.json must be 1–64 UTF-8 bytes.',
      );
    }
    name = raw.trim();
  }

  String? tagline;
  if (metadata.containsKey('tagline')) {
    final raw = metadata['tagline'];
    if (raw is! String || utf8.encode(raw.trim()).length > 160) {
      throw const FormatException(
        'tagline in devolve.json must be at most 160 UTF-8 bytes.',
      );
    }
    tagline = raw.trim();
  }

  String? description;
  if (metadata.containsKey('description')) {
    final raw = metadata['description'];
    if (raw is! String || utf8.encode(raw.trim()).length > 4000) {
      throw const FormatException(
        'description in devolve.json must be at most 4000 UTF-8 bytes.',
      );
    }
    description = raw.trim();
  }

  String? iconPath;
  HubImage? icon;
  if (metadata.containsKey('icon')) {
    final raw = metadata['icon'];
    if (raw is! String || !pathOK(raw)) {
      throw const FormatException(
        'icon in devolve.json must be a relative file path in the build folder.',
      );
    }
    final mime = _imageMimeType(raw);
    final bytes = files[raw];
    if (bytes == null || bytes.isEmpty || bytes.length > maxIconBytes) {
      throw FormatException(
        'Include an icon image (1–256 KiB) at $raw in the build folder.',
      );
    }
    iconPath = raw;
    icon = HubImage(bytes, mimeType: mime);
  }

  List<String>? screenshotPaths;
  List<HubImage>? screenshots;
  if (metadata.containsKey('screenshots')) {
    final raw = metadata['screenshots'];
    if (raw is! List ||
        raw.length > maxScreenshots ||
        raw.any((item) => item is! String || !pathOK(item)) ||
        raw.toSet().length != raw.length) {
      throw const FormatException(
        'screenshots in devolve.json must be up to 8 distinct relative image paths.',
      );
    }
    screenshotPaths = List<String>.from(raw);
    screenshots = <HubImage>[];
    for (final path in screenshotPaths) {
      final mime = _imageMimeType(path);
      final bytes = files[path];
      if (bytes == null || bytes.isEmpty || bytes.length > maxScreenshotBytes) {
        throw FormatException(
          'Include a screenshot image (1–1024 KiB) at $path in the build folder.',
        );
      }
      screenshots.add(HubImage(bytes, mimeType: mime));
    }
  }

  List<String>? tags;
  if (metadata.containsKey('tags')) {
    final raw = metadata['tags'];
    if (raw is! List ||
        raw.length > maxTags ||
        raw.any(
          (t) => t is! String || t.trim().isEmpty || t.trim().length > 24,
        )) {
      throw const FormatException(
        'tags in devolve.json must be up to 8 strings of 1–24 characters.',
      );
    }
    final normalized = [for (final t in raw) (t as String).trim()];
    if (normalized.toSet().length != normalized.length) {
      throw const FormatException('tags in devolve.json must be distinct.');
    }
    tags = normalized;
  }

  ({int min, int max})? players;
  if (metadata.containsKey('players')) {
    final raw = metadata['players'];
    if (raw is! Json ||
        raw.keys.any((k) => k != 'min' && k != 'max') ||
        raw['min'] is! int ||
        raw['max'] is! int ||
        (raw['min'] as int) < 1 ||
        (raw['max'] as int) < (raw['min'] as int)) {
      throw const FormatException(
        'players in devolve.json must be {"min": int, "max": int} with 1 <= min <= max.',
      );
    }
    players = (min: raw['min'] as int, max: raw['max'] as int);
  }

  String? version;
  if (metadata.containsKey('version')) {
    final raw = metadata['version'];
    if (raw is! String || raw.trim().isEmpty || raw.trim().length > 32) {
      throw const FormatException(
        'version in devolve.json must be 1–32 characters.',
      );
    }
    version = raw.trim();
  }

  final manifest = ReleaseListingManifest(
    name: name,
    tagline: tagline,
    description: description,
    icon: icon,
    iconPath: iconPath,
    screenshots: screenshots,
    screenshotPaths: screenshotPaths,
    tags: tags,
    players: players,
    version: version,
  );
  return manifest.isEmpty ? null : manifest;
}

/// The listing is intentionally separate from the immutable gameplay build.
/// Persist its normalized fields and only the images it references. Assets can
/// be deduplicated across drafts and are verified again before promotion.
final class ListingSnapshot {
  ListingSnapshot._(this.metadata, this.assets);

  factory ListingSnapshot.capture(ReleaseBuild build) {
    final listing = build.listing;
    final assets = <String, String>{};
    for (final path in <String>{
      ?listing?.iconPath,
      ...?listing?.screenshotPaths,
    }) {
      assets[path] = fileCid(build.files[path]!);
    }
    return ListingSnapshot._(listing?.report() ?? {}, assets);
  }

  final Json metadata;
  final Map<String, String> assets;

  Json toJson() => {'listing': metadata, 'assets': assets};

  static Future<ReleaseListingManifest?> restore(
    Json snapshot,
    Uint8List? Function(String cid) read,
  ) async {
    final assets = object(snapshot['assets']);
    if (assets.length > maxScreenshots + 1) {
      throw const FormatException('Too many listing images.');
    }
    final files = <String, Uint8List>{};
    for (final asset in assets.entries) {
      final cid = asset.value;
      if (cid is! String || !validBlobCid(cid) || !pathOK(asset.key)) {
        throw const FormatException('Invalid draft asset.');
      }
      final bytes = read(cid);
      if (bytes == null ||
          bytes.length > maxScreenshotBytes ||
          fileCid(bytes) != cid) {
        throw const FormatException('Missing or changed draft image.');
      }
      files[asset.key] = bytes;
    }
    return _parseListingManifest(object(snapshot['listing']), files);
  }
}

class ReleaseBuild {
  ReleaseBuild._(
    this.files,
    this.entry,
    this.startup,
    this.services,
    this.agent,
    this.worker,
    this.physics,
    this.playerCollections,
    this.listing, {
    this.game,
  });
  final Map<String, Uint8List> files;
  final String entry;
  final String? game;
  final Json? startup;
  final List<String> services;
  final Json? agent, worker, physics;
  final List<String> playerCollections;
  final ReleaseListingManifest? listing;
  List<String> get largeFiles => [
    for (final file in files.entries)
      if (file.value.length > blueskyMaxBlobBytes) file.key,
  ];
  List<String> get pages => files.keys.where(_html.hasMatch).toList();
  ReleaseBuild withEntry(String path) {
    if (!pages.contains(path)) {
      throw const FormatException('Choose an HTML entry page from this build.');
    }
    return ReleaseBuild._(
      files,
      path,
      startup == null
          ? null
          : {
              for (final group in startup!.entries)
                group.key: (group.value as List)
                    .where((p) => p != path)
                    .toList(),
            },
      services,
      agent,
      worker,
      physics,
      playerCollections,
      listing,
      game: game,
    );
  }

  Json report() => {
    'ok': true,
    'game': ?game,
    'entry': entry,
    'startup': ?startup,
    'files': files.length,
    'bytes': files.values.fold<int>(0, (n, bytes) => n + bytes.length),
    'largeFiles': largeFiles,
    'requiresLargeBlobPds': largeFiles.isNotEmpty,
    'services': services,
    if (playerCollections.isNotEmpty) 'playerCollections': playerCollections,
    if (worker != null) 'worker': worker,
    if (physics != null) 'physics': physics,
    if (listing != null && !listing!.isEmpty) 'listing': listing!.report(),
  };
}

Future<ReleaseBuild> inspectRelease(
  Iterable<ReleaseFile> input, {
  void Function(Uint8List)? validateModule,
  bool scanSecrets = true,
}) async {
  final entries = <String, ReleaseFile>{};
  var count = 0, total = 0;
  for (final file in input) {
    final path = file.path;
    if (skipReleasePath(path)) continue;
    validateReleasePath(path);
    if (entries.containsKey(path)) {
      throw FormatException('Duplicate release path $path.');
    }
    final config = path == 'devolve.json';
    if (!config) {
      count++;
      total += file.size;
    }
    if (file.size < 0 ||
        file.size > (config ? 16384 : maxFile) ||
        count > maxFiles ||
        total > maxBuild) {
      throw FormatException('Build exceeds the upload limits at $path.');
    }
    entries[path] = file;
  }
  Future<Uint8List> read(ReleaseFile input) async {
    final bytes = await input.read();
    if (bytes.length != input.size) {
      throw FormatException('Build file changed while reading ${input.path}.');
    }
    return bytes;
  }

  final configFile = entries.remove('devolve.json');
  final configBytes = configFile == null ? null : await read(configFile);
  // Listing metadata from the local configuration can also become public.
  if (scanSecrets && configBytes != null) {
    assertNoReleaseSecrets({'devolve.json': configBytes});
  }
  final metadata = configBytes == null
      ? null
      : object(jsonDecode(utf8.decode(configBytes)));
  if (metadata != null) {
    if (metadata['format'] != 1) {
      throw const FormatException('Use format 1 in devolve.json.');
    }
    for (final key in metadata.keys) {
      if (!_manifestAllowedKeys.contains(key)) {
        throw FormatException('Unknown field "$key" in devolve.json.');
      }
    }
  }
  final String? game;
  if (metadata?.containsKey('game') == true) {
    final rawGame = metadata!['game'];
    if (rawGame is! String || !isGameKey(rawGame)) {
      throw const FormatException(
        'game in devolve.json must be a 13-character TID or a reverse-domain ID (e.g. gg.devolve.mygame).',
      );
    }
    game = rawGame;
  } else {
    game = null;
  }
  final declared = metadata == null || !metadata.containsKey('services')
      ? const <String>[]
      : services(metadata['services']);
  final playerCollections = playerRecordCollections(metadata ?? const {});
  final agent = metadata?.containsKey('agent') == true
      ? agentDescriptor(metadata!['agent'])
      : null;
  final worker = metadata?.containsKey('worker') == true
      ? workerDescriptor(metadata!['worker'])
      : null;
  // Apply authoring defaults only here. Published manifests must be explicit.
  final hasPhysics = metadata?.containsKey('physics') == true;
  final physics = hasPhysics || declared.contains('physics')
      ? physicsDescriptor({
          'engine': 'reactphysics3d',
          if (hasPhysics) ...object(metadata!['physics']),
        })
      : null;
  final serviceList = <String>[
    if (physics != null) 'physics',
    if (worker?['world'] != null) 'stateful-worker',
    if (worker != null) 'stateless-worker',
  ];
  if (declared.any((service) => !serviceList.contains(service))) {
    throw const FormatException(
      'Declared worker services require matching worker configuration.',
    );
  }
  final names = entries.keys.toList()..sort();
  final pages = names.where(_html.hasMatch).toList();
  final entry = metadata?.containsKey('entry') == true
      ? metadata!['entry']
      : pages.contains('index.html')
      ? 'index.html'
      : pages.firstOrNull;
  if (entry is! String || !pages.contains(entry)) {
    throw const FormatException('The build needs a valid HTML entry page.');
  }
  if (agent != null) {
    final size = entries[agent['instructions']]?.size ?? 0;
    if (size < 1 || size > 65536) {
      throw const FormatException(
        'Include the declared agent guide (1–65536 bytes).',
      );
    }
  }
  final validatedModules = <String, Uint8List>{};
  if (worker != null) {
    for (final path in {
      worker['module'],
      ...(worker['modules'] as List? ?? const []),
    }.nonNulls) {
      final module = entries[path];
      if (module == null || module.size > maxWorker) {
        throw FormatException(
          'Include a Wasm worker of up to 512 KiB at $path.',
        );
      }
      final bytes = await read(module);
      validateWorker(bytes);
      validateModule?.call(bytes);
      validatedModules[path as String] = bytes;
    }
  }
  final files = <String, Uint8List>{
    for (final name in names)
      name: validatedModules[name] ?? await read(entries[name]!),
  };
  if (scanSecrets) {
    assertNoReleaseSecrets(files);
  }
  final listing = await _parseListingManifest(metadata, files);
  return ReleaseBuild._(
    files,
    entry,
    _startup(metadata ?? const {}, entry, {
      for (final f in files.entries) f.key: f.value.length,
    }),
    serviceList,
    agent,
    worker,
    physics,
    playerCollections,
    listing,
    game: game,
  );
}

/// Bind a destination to the exact module bytes and room policy. Only call
/// after checking the manifest key against the publisher's strong reference.
List<Json> workerHttpGrants(Json manifest) {
  if (manifest['worker'] == null) return const [];
  final worker = workerDescriptor(manifest['worker']);
  final cids = {
    for (final file in manifest['files'] as List)
      file['path']: file['blob']['ref'][r'$link'],
  };
  return [
    for (final rule in worker['http'] ?? const [])
      {
        ...object(rule),
        'moduleCid': cids[rule['module']],
        'world': worker['world'],
      },
  ];
}

/// Read the live developer listing and verify its pinned build, including
/// releases stored under a separate DID.
Future<({Json listing, Json manifest})> publishedGameBuild(
  String publisher,
  String game,
  Future<Json?> Function(String did, String collection, String key) read,
) async {
  if (!validDid(publisher) || !isGameKey(game)) {
    throw const FormatException('Invalid publisher or game.');
  }
  final listing = await read(publisher, catalogCollection, game);
  final value = object(listing?['value']);
  final ref = value['build'] ?? value['release'];
  final target = ref is Map ? parseBuildUri(ref['uri']) : null;
  if (value[r'$type'] != catalogCollection ||
      target == null ||
      !validRecordCid(ref['cid']) ||
      listing?['uri'] != 'at://$publisher/$catalogCollection/$game') {
    throw const FormatException(
      'Expected a published game with a pinned build.',
    );
  }
  final row = await read(target.did, buildCollection, target.key);
  final manifest = object(row?['value']);
  if (row?['uri'] != ref['uri'] ||
      row?['cid'] != ref['cid'] ||
      manifestKey(manifest) != target.key) {
    throw const FormatException('Published build mismatch.');
  }
  return (listing: value, manifest: manifest);
}

Future<List<Json>> publishedWorkerHttpGrants(
  String publisher,
  String game,
  Future<Json?> Function(String did, String collection, String key) read,
) async => workerHttpGrants(
  (await publishedGameBuild(publisher, game, read)).manifest,
);

List<Json> secretGrants(List<Json> grants, String name) => [
  for (final grant in grants)
    if (grant['auth']?['secret'] == name) grant,
];
