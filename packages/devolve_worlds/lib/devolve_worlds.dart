/// AT Protocol records shared by directory readers and realtime hosts.
library;

import 'src/world_enums.dart';
export 'src/physics_scene.dart';
export 'src/world_enums.dart';

const worldCollection = 'gg.devolve.world';
const worldRkeyPattern = r'[A-Za-z0-9._:~-]{1,512}';
final _worldRkey = RegExp('^$worldRkeyPattern\$');

/// An AT Protocol record key for a World.
bool isWorldRkey(String key) =>
    _worldRkey.hasMatch(key) && key != '.' && key != '..';
const _didSyntax = r'did:[a-z]+:[A-Za-z0-9.%:_-]+';
final _did = RegExp('^' + _didSyntax + r'$');
final _game = RegExp(
  '^at://(' + _didSyntax + r')/gg\.devolve\.game\.catalog/([A-Za-z0-9._:~-]+)$',
);

/// The host DID and key come from the containing repo and record path.
final class WorldId {
  const WorldId(this.hostDid, this.rkey);
  final String hostDid;
  final String rkey;
  String get key => '$hostDid/$rkey';
  String get atUri => 'at://$hostDid/$worldCollection/$rkey';
}

/// A world read from a particular repository. Older worlds may omit listing
/// fields, but any supplied access restrictions must be valid.
final class WorldRecord extends _WorldFields {
  WorldRecord.fromJson(this.id, Map<String, dynamic> value) : super(value);
  final WorldId id;

  String? get gameUri => _gameUri;
  bool? get listed => _listed;
  WorldStatus? get status => _status;
  int? get capacity => _capacity;
  String? get createdAt => _text('createdAt');
  DateTime? get expiresAt => _expiresAt;

  bool isExpired([DateTime? now]) {
    final end = _expiresAt;
    if (end == null) return false;
    return !end.isAfter((now ?? DateTime.now()).toUtc());
  }

  WorldStatus? effectiveStatus([DateTime? now]) {
    final current = _status;
    if (current == null) return null;
    return isExpired(now) ? WorldStatus.expired : current;
  }
}

/// The body of a gg.devolve.world record, independent of its owner.
/// Constructing a record does not publish it or start a server.
final class WorldRecordData extends _WorldFields {
  factory WorldRecordData({
    required String gameUri,
    required bool listed,
    required WorldHosting hosting,
    required int capacity,
    required DateTime createdAt,
    DateTime? expiresAt,
    WorldStatus status = WorldStatus.active,
    String? inviteHash,
    Iterable<String>? allowedDids,
    String? label,
    String? endpoint,
    Object? config,
  }) => WorldRecordData.fromJson({
    r'$type': worldCollection,
    'game': gameUri,
    'listed': listed,
    'hosting': hosting.wireValue,
    'status': status.wireValue,
    'capacity': capacity,
    'createdAt': createdAt.toUtc().toIso8601String(),
    if (expiresAt != null) 'expiresAt': expiresAt.toUtc().toIso8601String(),
    'inviteHash': ?inviteHash,
    'allowedDids': ?allowedDids?.toList(),
    'label': ?label,
    'endpoint': ?endpoint,
    'config': ?config,
  });

  /// Check all fields required by the world lexicon for a complete record.
  /// Releases that predate the hosting field do not imply managed hosting.
  WorldRecordData.fromJson(super.value) {
    final start = _date('createdAt');
    final end = _expiresAt;
    if (publisherDid == null ||
        _listed == null ||
        _status == null ||
        _capacity == null ||
        start == null ||
        (end != null && !end.isAfter(start))) {
      throw const FormatException('Incomplete or invalid world record');
    }
    createdAt = start;
    expiresAt = end;
  }

  String get gameUri => _gameUri!;
  bool get listed => _listed!;
  WorldStatus get status => _status!;
  int get capacity => _capacity!;
  late final DateTime createdAt;
  late final DateTime? expiresAt;

  bool isExpired([DateTime? now]) {
    final end = expiresAt;
    if (end == null) return false;
    return !end.isAfter((now ?? DateTime.now()).toUtc());
  }

  WorldStatus effectiveStatus([DateTime? now]) =>
      isExpired(now) ? WorldStatus.expired : status;

  Map<String, dynamic> toJson() => {
    ..._value,
    r'$type': worldCollection,
    'inviteHash': ?inviteHash,
    'allowedDids': ?allowedDids?.toList(),
  };
}

/// Share decoding and access validation between full records and older
/// repository reads, which may be missing fields required for discovery.
sealed class _WorldFields {
  _WorldFields(Map<String, dynamic> value) : _value = Map.unmodifiable(value) {
    if (value.containsKey(r'$type') && value[r'$type'] != worldCollection) {
      throw const FormatException('Invalid world record type');
    }
    _listed = _readListed();
    hosting = _enum('hosting', WorldHosting.values);
    _status = _enum('status', WorldStatus.storedValues);
    _expiresAt = _readOptionalDate('expiresAt');
    label = _optionalString('label', 120);
    endpoint = _readEndpoint();
    final limit = hosting == WorldHosting.managed ? 64 : 256;
    final count = value['capacity'];
    if (value.containsKey('capacity') &&
        (count is! int || count < 1 || count > limit)) {
      throw FormatException('World capacity must be between 1 and $limit');
    }
    inviteHash = _readInviteHash();
    allowedDids = _readAllowedDids();
  }

  final Map<String, dynamic> _value;

  String? _text(String name) => switch (_value[name]) {
    final String text => text,
    _ => null,
  };
  DateTime? _date(String key) => DateTime.tryParse(_text(key) ?? '')?.toUtc();
  DateTime? _readOptionalDate(String key) {
    if (!_value.containsKey(key) || _value[key] == null) return null;
    final parsed = _date(key);
    if (parsed == null) {
      throw FormatException('Invalid world record field: $key');
    }
    return parsed;
  }

  bool? _readListed() {
    if (!_value.containsKey('listed')) return null;
    final raw = _value['listed'];
    if (raw is bool) return raw;
    throw const FormatException('Invalid world record field: listed');
  }

  String? get _gameUri => switch (_text('game')) {
    final String uri when uri.isNotEmpty => uri,
    _ => null,
  };
  String? get publisherDid => _game.firstMatch(_gameUri ?? '')?.group(1);
  T? _enum<T extends WorldValue>(String key, List<T> values) {
    if (!_value.containsKey(key)) return null;
    for (final item in values) {
      if (item.wireValue == _value[key]) return item;
    }
    throw FormatException('Invalid world record field: $key');
  }

  late final bool? _listed;
  late final WorldHosting? hosting;
  late final WorldStatus? _status;
  late final DateTime? _expiresAt;
  late final String? inviteHash;
  late final Set<String>? allowedDids;
  int? get _capacity => _value['capacity'] as int?;

  String? _readEndpoint() {
    if (_value.containsKey('invite') || _value.containsKey('ticket')) {
      throw const FormatException(
        'Credentials cannot be published in a world record',
      );
    }
    final value = _optionalString('endpoint', 256);
    if (value == null) return null;
    final uri = Uri.tryParse(value);
    if (uri == null ||
        !{'ws', 'wss'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment ||
        uri.queryParameters.containsKey('ticket') ||
        uri.queryParameters.containsKey('invite')) {
      throw const FormatException('Invalid public world endpoint');
    }
    return value;
  }

  String? _readInviteHash() {
    if (!_value.containsKey('inviteHash')) return null;
    final hash = _text('inviteHash');
    if (hash == null || !RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(hash)) {
      throw const FormatException('Invalid inviteHash');
    }
    return hash.toLowerCase();
  }

  Object? get config => _value['config'];

  late final String? endpoint;
  late final String? label;
  String? _optionalString(String name, int max) {
    final value = _value[name];
    if (value == null) return null;
    if (value is String && value.length <= max) return value;
    throw FormatException('Invalid world record field: $name');
  }

  Set<String>? _readAllowedDids() {
    final values = _value['allowedDids'];
    if (!_value.containsKey('allowedDids')) return null;
    if (values is! List ||
        values.isEmpty ||
        values.length > 64 ||
        values.any(
          (v) => v is! String || v.length > 256 || !_did.hasMatch(v),
        )) {
      throw const FormatException('invalid allowedDids');
    }
    return Set.unmodifiable(values.cast<String>());
  }
}
