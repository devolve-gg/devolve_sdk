/// The games hub's record model (lexicons/ in this package).
///
/// A published game is a `gg.devolve.game.catalog` record in the
/// DEVELOPER'S OWN repository: name, tagline, where it is played, cover art
/// and screenshots as blobs, tags, the player range, when it last changed.
/// Devolve indexes these records into a directory; it never owns them —
/// the network is the catalog. [ActivityEvent] is the cross-game envelope a
/// game's service account publishes for the hub's feed.
library;

import 'dart:convert';
import 'dart:math';

/// The catalog record: one per game, key a TID, in the developer's repo.
const catalogCollection = 'gg.devolve.game.catalog';

/// One thing that happened in a game, in a shape every game shares.
const activityCollection = 'gg.devolve.game.activity';

/// Image types a catalog blob may carry (the lexicon's `accept`).
const catalogImageTypes = {'image/png', 'image/webp', 'image/jpeg'};

const maxCardImageBytes = 64 * 1024;
const maxIconBytes = 256 * 1024;
const maxScreenshotBytes = 1024 * 1024;
const maxTags = 8;
const maxScreenshots = 8;

final _blobCid = RegExp(r'^bafkrei[a-z2-7]{52}$');
final _tidPattern = RegExp(r'^[234567abcdefghijklmnopqrstuvwxyz]{13}$');

/// An image to upload with a listing: its bytes become a blob in the
/// developer's repository before the record is written.
final class HubImage {
  const HubImage(this.bytes, {this.mimeType = 'image/png'});

  final List<int> bytes;
  final String mimeType;

  /// The lexicon blob descriptor for an uploaded image.
  Map<String, dynamic> descriptor(String cid) => {
    r'$type': 'blob',
    'ref': {r'$link': cid},
    'mimeType': mimeType,
    'size': bytes.length,
  };
}

/// A game as a developer lists it. [toRecord] is the lexicon record once
/// every image is a blob; [fromRecord] reads one back (from a repository or
/// the directory) and refuses what does not fit the lexicon.
final class GameListing {
  const GameListing({
    required this.name,
    required this.playUrl,
    required this.updatedAt,
    this.tagline = '',
    this.description = '',
    this.spectateUrl,
    this.build,
    this.icon,
    this.cardImage,
    this.screenshots = const [],
    this.tags = const [],
    this.players,
    this.version,
  });

  final String name;
  final String tagline;
  final String description;
  final Uri playUrl;
  final ({String uri, String cid})? build;

  /// A read-only page for a live or finished game, when the game has one.
  final Uri? spectateUrl;
  final HubImage? icon, cardImage;
  final List<HubImage> screenshots;
  final List<String> tags;
  final ({int min, int max})? players;
  final String? version;
  final DateTime updatedAt;

  /// The catalog record with every image already a blob ([icon] and
  /// [screenshots] are the descriptors the repository returned).
  Map<String, dynamic> toRecord({
    Map<String, dynamic>? icon,
    Map<String, dynamic>? cardImage,
    List<Map<String, dynamic>> screenshots = const [],
  }) => {
    r'$type': catalogCollection,
    'name': name,
    'tagline': tagline,
    if (description.isNotEmpty) 'description': description,
    'playUrl': playUrl.toString(),
    if (build case final ref?) 'build': {'uri': ref.uri, 'cid': ref.cid},
    'spectateUrl': ?spectateUrl?.toString(),
    'icon': ?icon,
    'cardImage': ?cardImage,
    if (screenshots.isNotEmpty) 'screenshots': screenshots,
    if (tags.isNotEmpty) 'tags': tags,
    if (players != null) 'players': {'min': players!.min, 'max': players!.max},
    'version': ?version,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
  };

  /// Reads a catalog record into a listing plus its blob descriptors.
  static GameRecord fromRecord(Map<String, dynamic> record) {
    if (record[r'$type'] != catalogCollection) {
      throw const FormatException('Not a game catalog record.');
    }
    final name = record['name'];
    if (name is! String || name.isEmpty || utf8.encode(name).length > 64) {
      throw const FormatException('name must be 1-64 characters.');
    }
    final play = _url(record['playUrl'], 'playUrl');
    final updatedAt = DateTime.tryParse(record['updatedAt'] as String? ?? '');
    if (updatedAt == null) {
      throw const FormatException('updatedAt must be a datetime.');
    }
    final tagline = record['tagline'];
    if (tagline != null &&
        (tagline is! String || utf8.encode(tagline).length > 160)) {
      throw const FormatException('tagline must be at most 160 characters.');
    }
    final description = record['description'];
    if (description != null &&
        (description is! String || utf8.encode(description).length > 4000)) {
      throw const FormatException(
        'description must be at most 4000 characters.',
      );
    }
    final spectateUrl = record['spectateUrl'] == null
        ? null
        : _url(record['spectateUrl'], 'spectateUrl');
    final rawShots = record['screenshots'] ?? const [];
    if (rawShots is! List || rawShots.length > maxScreenshots) {
      throw const FormatException('At most 8 screenshots.');
    }
    final rawTags = record['tags'] ?? const [];
    if (rawTags is! List || rawTags.length > maxTags) {
      throw const FormatException('At most 8 tags.');
    }
    final rawPlayers = record['players'];
    ({int min, int max})? players;
    if (rawPlayers != null) {
      final min = rawPlayers is Map ? rawPlayers['min'] : null;
      final max = rawPlayers is Map ? rawPlayers['max'] : null;
      if (min is! int || max is! int || min < 1 || max < min) {
        throw const FormatException(
          'players must be {min, max}, 1 <= min <= max.',
        );
      }
      players = (min: min, max: max);
    }
    final version = record['version'];
    if (version != null && (version is! String || version.length > 32)) {
      throw const FormatException('version must be at most 32 characters.');
    }
    final rawBuild = record['build'];
    ({String uri, String cid})? build;
    if (rawBuild != null) {
      if (rawBuild is! Map ||
          rawBuild['uri'] is! String ||
          rawBuild['cid'] is! String ||
          !RegExp(
            r'^at://did:[^/]+/gg\.devolve\.game\.build/[a-f0-9]{32}$',
          ).hasMatch(rawBuild['uri'] as String) ||
          !RegExp(
            r'^bafyrei[a-z2-7]{52}$',
          ).hasMatch(rawBuild['cid'] as String)) {
        throw const FormatException('Invalid game build reference.');
      }
      build = (uri: rawBuild['uri'] as String, cid: rawBuild['cid'] as String);
    }
    return GameRecord(
      build: build,
      name: name,
      tagline: tagline as String? ?? '',
      description: description as String? ?? '',
      playUrl: play,
      spectateUrl: spectateUrl,
      cardImage: record['cardImage'] == null
          ? null
          : _blob(record['cardImage'], maxCardImageBytes),
      icon: record['icon'] == null ? null : _blob(record['icon'], maxIconBytes),
      screenshots: [
        for (final shot in rawShots) _blob(shot, maxScreenshotBytes),
      ],
      tags: [for (final tag in rawTags) _tag(tag)],
      players: players,
      version: version as String?,
      updatedAt: updatedAt,
    );
  }

  static Uri _url(Object? value, String field) {
    final uri = value is String ? Uri.tryParse(value) : null;
    if (uri == null || !(uri.isScheme('https') || uri.isScheme('http'))) {
      throw FormatException('$field must be an http(s) URL.');
    }
    return uri;
  }

  /// A lexicon blob reference (`{ $type, ref: { $link }, mimeType, size }`).
  static Map<String, dynamic> _blob(Object? value, int maxBytes) {
    if (value is! Map) throw const FormatException('Image must be a blob.');
    final ref = value['ref'];
    final link = ref is Map ? ref[r'$link'] : null;
    final size = value['size'], mime = value['mimeType'];
    if (link is! String ||
        !_blobCid.hasMatch(link) ||
        size is! int ||
        size < 1 ||
        size > maxBytes ||
        mime is! String ||
        !catalogImageTypes.contains(mime)) {
      throw const FormatException('Invalid image blob.');
    }
    return {
      r'$type': 'blob',
      'ref': {r'$link': link},
      'mimeType': mime,
      'size': size,
    };
  }

  static String _tag(Object? value) {
    if (value is! String || value.isEmpty || value.length > 24) {
      throw const FormatException('Tags are 1-24 character strings.');
    }
    return value;
  }
}

/// A catalog record as read: the listing with its images as blob descriptors.
final class GameRecord {
  const GameRecord({
    this.build,
    required this.name,
    required this.tagline,
    required this.description,
    required this.playUrl,
    required this.spectateUrl,
    required this.icon,
    this.cardImage,
    required this.screenshots,
    required this.tags,
    required this.players,
    required this.version,
    required this.updatedAt,
  });

  final String name, tagline, description;
  final String? version;
  final Uri playUrl;
  final ({String uri, String cid})? build;
  final Uri? spectateUrl;
  final Map<String, dynamic>? icon, cardImage;
  final List<Map<String, dynamic>> screenshots;
  final List<String> tags;
  final ({int min, int max})? players;
  final DateTime updatedAt;

  /// The CID of the icon blob, when the record has one.
  String? get iconCid => (icon?['ref'] as Map?)?[r'$link'] as String?;

  /// The lexicon record (what a repository holds).
  Map<String, dynamic> toRecord() => GameListing(
    name: name,
    tagline: tagline,
    description: description,
    playUrl: playUrl,
    build: build,
    spectateUrl: spectateUrl,
    tags: tags,
    players: players,
    version: version,
    updatedAt: updatedAt,
  ).toRecord(icon: icon, cardImage: cardImage, screenshots: screenshots);
}

/// One cross-game event (the activity envelope).
final class ActivityEvent {
  const ActivityEvent({
    required this.gameUri,
    required this.gameCid,
    required this.kind,
    required this.title,
    required this.at,
    this.detail = '',
    this.players = const [],
    this.spectateUrl,
  });

  /// The catalog record this belongs to:
  /// `at://<developer did>/gg.devolve.game.catalog/<tid>`.
  final String gameUri;
  final String gameCid;
  final String kind, title, detail;
  final List<String> players;
  final Uri? spectateUrl;
  final DateTime at;

  Map<String, dynamic> toRecord() => {
    r'$type': activityCollection,
    'game': {'uri': gameUri, 'cid': gameCid},
    'kind': kind,
    'title': title,
    if (detail.isNotEmpty) 'detail': detail,
    if (players.isNotEmpty) 'players': players,
    'spectateUrl': ?spectateUrl?.toString(),
    'at': at.toUtc().toIso8601String(),
  };
}

/// A record key: a TID (sortable, 13 base32 characters), as the lexicons'
/// `key: tid` asks — a millisecond clock in the high bits, randomness in
/// the low ones, so keys sort by publication time.
String tid({DateTime? now, Random? random}) {
  final source = random ?? Random.secure();
  final millis = BigInt.from((now ?? DateTime.now()).millisecondsSinceEpoch);
  var value =
      (millis << 22) |
      (BigInt.from(source.nextInt(1 << 11)) << 11) |
      BigInt.from(source.nextInt(1 << 11));
  const alphabet = '234567abcdefghijklmnopqrstuvwxyz';
  var out = '';
  for (var i = 0; i < 13; i++) {
    out = alphabet[(value & BigInt.from(31)).toInt()] + out;
    value >>= 5;
  }
  return out;
}

/// Whether [key] is a valid catalog or activity record key.
bool isTid(String key) => _tidPattern.hasMatch(key);

/// Regex source matching a single lowercase reverse-domain game key
/// (3+ dot-separated DNS-style labels, e.g. `gg.devolve.neocycle`).
/// Callers must also enforce `key.length <= 128` (as [isReverseDomainGameKey] does).
const reverseDomainGameKeySource =
    r'[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?){2,}';

/// Regex source matching either a 13-character TID or a reverse-domain game key.
const gameKeyPatternSource =
    r'(?:[234567abcdefghijklmnopqrstuvwxyz]{13}|'
    '$reverseDomainGameKeySource'
    r')';

final _reverseDomainGameKeyPattern = RegExp('^$reverseDomainGameKeySource\$');
final _handleLabelPattern = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');

/// Whether [key] is a valid reverse-domain game key (e.g. `gg.devolve.neocycle`).
bool isReverseDomainGameKey(String key) =>
    key.length <= 128 && _reverseDomainGameKeyPattern.hasMatch(key);

/// Whether [key] is a valid game catalog record key (13-char TID or reverse-domain ID).
bool isGameKey(String key) => isTid(key) || isReverseDomainGameKey(key);

/// Reverses an AT Protocol handle into its reverse-domain prefix.
/// Example: `devolve.gg` -> `gg.devolve`, `@alice.example.com` -> `com.example.alice`.
String? reverseDomainPrefix(String? handle) {
  if (handle == null) return null;
  var normalized = handle.trim().toLowerCase();
  if (normalized.startsWith('@')) normalized = normalized.substring(1);
  if (normalized.endsWith('.')) {
    normalized = normalized.substring(0, normalized.length - 1);
  }
  final parts = normalized.split('.');
  if (parts.length < 2 ||
      parts.any((part) => !_handleLabelPattern.hasMatch(part))) {
    return null;
  }
  return parts.reversed.join('.');
}

/// Returns whether [handle] is allowed to own [key].
/// TIDs are always allowed; reverse-domain keys must start with the reversed
/// verified handle followed by at least one game segment (e.g. `gg.devolve.tron`).
bool handleOwnsGameKey(String? handle, String key) {
  if (isTid(key)) return true;
  if (!isReverseDomainGameKey(key)) return false;
  final prefix = reverseDomainPrefix(handle);
  if (prefix == null) return false;
  return key.startsWith('$prefix.') && key.length > prefix.length + 1;
}
