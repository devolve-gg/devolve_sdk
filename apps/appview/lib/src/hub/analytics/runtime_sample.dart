/// The runtime analytics sample: what an enrolled runtime reports about the
/// peers connected to the Worlds it hosts, and the only shape the collector
/// accepts.
///
/// The caller is an authenticated worker (the runtime holds a worker token),
/// so a malformed batch is refused with 400 rather than swallowed. A batch
/// is still accepted whole or not at all, so a retry after a partial write
/// can never be half-applied.
///
/// Nothing in a sample identifies a player or a World: accounts and Worlds
/// are 16-byte HMAC keys derived by the runtime under the installation-wide
/// daily secret the AppView issued. The AppView never sees a DID or a World
/// address here.
library;

import 'dart:convert';

import '../directory.dart' show catalogUriPattern;
import 'analytics.dart';

/// A World's contribution to one sample.
typedef RuntimeWorldSample = ({
  String id,
  String? game,
  int connected,
  int reserved,
  int capacity,
});

/// One decoded, validated sample.
typedef RuntimeSample = ({
  String boot,
  int seq,
  DateTime at,
  String day,
  int connected,
  int reserved,
  int capacity,
  List<String> accounts,
  List<String> seen,
  List<RuntimeWorldSample> worlds,
  List<String> used,

  /// The game each used World was serving, keyed by the derived World key.
  /// Absent entries mean the runtime did not know (a World hosted without a
  /// catalog game), so that World counts installation-wide and for no game.
  Map<String, String> usedGames,

  /// Account keys by the game they were observed in: game URI -> the keys
  /// connected in it now and the keys seen there since the previous sample.
  /// Every key here is also in [accounts] or [seen]; an account in two games
  /// appears in both, and counts once for each. Absent when the runtime
  /// attributed no account to a game.
  Map<String, ({List<String> connected, List<String> seen})> accountGames,
  bool truncated,
});

/// The account keys attributed to one game in a sample.
typedef RuntimeGameAccounts = ({List<String> connected, List<String> seen});

/// A decoded batch.
typedef RuntimeBatch = ({List<RuntimeSample> samples});

/// Key shape: 16 bytes as 32 lowercase hex characters.
final runtimeKeyPattern = RegExp(r'^[0-9a-f]{32}$');

/// Boot IDs have the same shape as a key: 32 lowercase hex characters.
final runtimeBootPattern = runtimeKeyPattern;

const runtimeSampleVersion = 1;

/// The largest batch body the collector reads.
const runtimeMaxBodyBytes = 256 * 1024;

/// The most samples one batch may carry.
const runtimeMaxBatch = 50;

/// The most account keys one sample may carry.
const runtimeMaxAccountKeys = 4096;

/// The most World keys one sample may carry.
const runtimeMaxWorldKeys = 1024;

int? _count(Object? value) =>
    value is int && value >= 0 && value <= 1 << 31 ? value : null;

List<String>? _keys(Object? raw, int max) {
  if (raw is! List || raw.length > max) return null;
  final out = <String>[];
  for (final item in raw) {
    if (item is! String || !runtimeKeyPattern.hasMatch(item)) return null;
    out.add(item);
  }
  return out;
}

/// Parses one sample object. Null when it is not well-formed.
RuntimeSample? decodeRuntimeSample(Object? raw) {
  if (raw is! Map || raw.keys.any((k) => k is! String)) return null;
  final map = raw.cast<String, dynamic>();
  final boot = map['boot'];
  final seq = map['seq'];
  final atText = map['at'];
  final dayText = map['day'];
  final connected = _count(map['connected']);
  final reserved = _count(map['reserved']);
  final capacity = _count(map['capacity']);
  if (boot is! String ||
      !runtimeBootPattern.hasMatch(boot) ||
      seq is! int ||
      seq < 0 ||
      atText is! String ||
      dayText is! String ||
      connected == null ||
      reserved == null ||
      capacity == null) {
    return null;
  }
  final at = DateTime.tryParse(atText);
  if (at == null) return null;
  final atUtc = at.toUtc();
  final endOfDay =
      atUtc.hour == 0 &&
      atUtc.minute == 0 &&
      atUtc.second == 0 &&
      atUtc.millisecond == 0 &&
      atUtc.microsecond == 0;
  if (dayText != analyticsDay(atUtc) &&
      !(endOfDay &&
          dayText == analyticsDay(atUtc.subtract(const Duration(days: 1))))) {
    return null;
  }
  final accounts = _keys(map['accounts'], runtimeMaxAccountKeys);
  final seen = _keys(map['seen'], runtimeMaxAccountKeys);
  final used = _keys(map['used'], runtimeMaxWorldKeys);
  final rawWorlds = map['worlds'];
  if (accounts == null ||
      seen == null ||
      used == null ||
      rawWorlds is! List ||
      rawWorlds.length > runtimeMaxWorldKeys) {
    return null;
  }
  // Per-game attribution of used Worlds: a map from a used World key to a
  // catalog URI. Absent is the normal case for a runtime hosting a World
  // with no catalog game. Every key must be a World the sample also lists
  // as used, and every value a well-formed catalog URI; anything else is a
  // shape error, and the whole batch is refused.
  final usedGames = <String, String>{};
  final rawUsedGames = map['usedGames'];
  if (rawUsedGames != null) {
    if (rawUsedGames is! Map || rawUsedGames.keys.any((k) => k is! String)) {
      return null;
    }
    for (final entry in rawUsedGames.entries) {
      final world = entry.key as String;
      final game = entry.value;
      if (!runtimeKeyPattern.hasMatch(world) ||
          !used.contains(world) ||
          game is! String ||
          game.length > 512 ||
          !catalogUriPattern.hasMatch(game)) {
        return null;
      }
      usedGames[world] = game;
    }
  }
  // Per-game account attribution: game URI -> the account keys connected in
  // that game now and the keys seen there since the previous sample. Every
  // key must also appear in `accounts` or `seen`, so a per-game list can
  // never name a key the installation-wide lists omit; every game must be a
  // catalog URI. Anything else fails the batch, like every other shape rule.
  final accountGames = <String, RuntimeGameAccounts>{};
  final rawAccountGames = map['accountGames'];
  if (rawAccountGames != null) {
    if (rawAccountGames is! Map ||
        rawAccountGames.keys.any((k) => k is! String)) {
      return null;
    }
    for (final entry in rawAccountGames.entries) {
      final game = entry.key as String;
      if (game.isEmpty ||
          game.length > 512 ||
          !catalogUriPattern.hasMatch(game)) {
        return null;
      }
      final raw = entry.value;
      if (raw is! Map || raw.keys.any((k) => k is! String)) return null;
      final connected = _keys(raw['connected'], runtimeMaxAccountKeys);
      final seenInGame = _keys(raw['seen'], runtimeMaxAccountKeys);
      if (connected == null || seenInGame == null) return null;
      for (final key in connected) {
        if (!accounts.contains(key)) return null;
      }
      for (final key in seenInGame) {
        if (!seen.contains(key)) return null;
      }
      accountGames[game] = (connected: connected, seen: seenInGame);
    }
  }
  final worlds = <RuntimeWorldSample>[];
  for (final item in rawWorlds) {
    if (item is! Map || item.keys.any((k) => k is! String)) return null;
    final w = item.cast<String, dynamic>();
    final id = w['id'];
    final game = w['game'];
    final wConnected = _count(w['connected']);
    final wReserved = _count(w['reserved']);
    final wCapacity = _count(w['capacity']);
    if (id is! String ||
        !runtimeKeyPattern.hasMatch(id) ||
        (game != null &&
            (game is! String ||
                game.length > 512 ||
                !catalogUriPattern.hasMatch(game))) ||
        wConnected == null ||
        wReserved == null ||
        wCapacity == null) {
      return null;
    }
    worlds.add((
      id: id,
      game: game as String?,
      connected: wConnected,
      reserved: wReserved,
      capacity: wCapacity,
    ));
  }
  final truncated = map['truncated'];
  if (truncated != null && truncated is! bool) return null;
  return (
    boot: boot,
    seq: seq,
    at: atUtc,
    day: dayText,
    connected: connected,
    reserved: reserved,
    capacity: capacity,
    accounts: accounts,
    seen: seen,
    worlds: worlds,
    used: used,
    usedGames: usedGames,
    accountGames: accountGames,
    truncated: truncated == true,
  );
}

/// Decodes a batch body (`{v:1, samples:[…]}`). Null when the body is not a
/// JSON object of the current version with 1–[runtimeMaxBatch] well-formed
/// samples. A batch is accepted whole or not at all.
RuntimeBatch? decodeRuntimeBatch(String body) {
  if (utf8.encode(body).length > runtimeMaxBodyBytes) return null;
  Object? decoded;
  try {
    decoded = jsonDecode(body);
  } on FormatException {
    return null;
  }
  if (decoded is! Map || decoded.keys.any((k) => k is! String)) return null;
  final map = decoded.cast<String, dynamic>();
  if (map['v'] != runtimeSampleVersion) return null;
  final rawSamples = map['samples'];
  if (rawSamples is! List ||
      rawSamples.isEmpty ||
      rawSamples.length > runtimeMaxBatch) {
    return null;
  }
  final samples = <RuntimeSample>[];
  for (final raw in rawSamples) {
    final sample = decodeRuntimeSample(raw);
    if (sample == null) return null;
    samples.add(sample);
  }
  // Sequence numbers within one boot must strictly increase in a batch, so
  // that a reordered batch cannot apply a newer sample before an older one.
  final seen = <String, int>{};
  for (final sample in samples) {
    final prior = seen[sample.boot];
    if (prior != null && sample.seq <= prior) return null;
    seen[sample.boot] = sample.seq;
  }
  return (samples: samples);
}

/// Encodes a batch body, the inverse of [decodeRuntimeBatch]. Used by tests
/// and the runtime's reporter.
String encodeRuntimeBatch(Iterable<RuntimeSample> samples) => jsonEncode({
  'v': runtimeSampleVersion,
  'samples': [
    for (final s in samples)
      {
        'boot': s.boot,
        'seq': s.seq,
        'at': s.at.toUtc().toIso8601String(),
        'day': s.day,
        'connected': s.connected,
        'reserved': s.reserved,
        'capacity': s.capacity,
        'accounts': s.accounts,
        'seen': s.seen,
        'worlds': [
          for (final w in s.worlds)
            {
              'id': w.id,
              'game': ?w.game,
              'connected': w.connected,
              'reserved': w.reserved,
              'capacity': w.capacity,
            },
        ],
        'used': s.used,
        if (s.usedGames.isNotEmpty) 'usedGames': s.usedGames,
        if (s.accountGames.isNotEmpty)
          'accountGames': {
            for (final entry in s.accountGames.entries)
              entry.key: {
                'connected': entry.value.connected,
                'seen': entry.value.seen,
              },
          },
        if (s.truncated) 'truncated': true,
      },
  ],
});
