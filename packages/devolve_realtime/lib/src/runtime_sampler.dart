/// Runtime analytics sampling: what an enrolled runtime reports about the
/// peers connected to the Worlds it hosts.
///
/// Pure with respect to IO and timers: the caller decides when a sample is
/// due (the reporter aligns to 15-second UTC boundaries) and where the
/// snapshots go. This class only reads the [WorldSupervisor] and turns it
/// into snapshots the AppView accepts.
///
/// What is reported, and what is not:
///
/// - No raw DID and no raw World address ever leaves the process. Accounts
///   become `HMAC(daySecret, domain || did)` and Worlds become
///   `HMAC(daySecret, domain || worldId)`, both truncated to 16 bytes.
///   `daySecret` is issued by the AppView per UTC day over the existing
///   authenticated worker channel and is the same for every enrolled runtime,
///   so the AppView can count distinct accounts across runtimes without ever
///   holding a DID. A secret is kept only for the correction window and the
///   derived keys are unordered sets in memory.
/// - A snapshot carries the *current* connected state (accounts, every
///   World's connected/reserved/capacity) and the *delta* of observations
///   since the previous snapshot (`seen`, `used`). The delta is what makes a
///   two-second visit count when it happens between two samples.
/// - A seat waiting out its reconnect grace keeps its slot but has no
///   transport: it counts as reserved, never as connected or occupied. This
///   is why the sampler reads [WorldInstance.connectedPeerCount] and the
///   per-peer transports instead of `metrics().peers`, which includes
///   reservations.
/// - At UTC midnight the day's secret rotates. The sampler first closes the
///   old day with a snapshot keyed under the old secret (the peers still
///   connected are included, so they count for both days under different
///   keys), then opens the new day.
library;

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'client/world_instance.dart';
import 'world_supervisor.dart';

/// Wire version of a runtime snapshot.
const runtimeSampleVersion = 1;

/// How often a runtime samples, in seconds. Samples land on aligned
/// boundaries of this interval.
const runtimeSampleSeconds = 15;

/// The largest number of account keys one snapshot carries. Past this the
/// snapshot is truncated and flagged; the installation is far outside the
/// design envelope at that point.
const runtimeMaxAccountKeys = 4096;

/// The largest number of Worlds one snapshot carries.
const runtimeMaxWorldKeys = 1024;

final _bootId = RegExp(r'^[0-9a-f]{32}$');

/// The UTC calendar day of [time] as `YYYY-MM-DD`.
String runtimeDay(DateTime time) {
  final utc = time.toUtc();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}';
}

String _previousDay(String day) {
  final parsed = DateTime.parse('${day}T00:00:00Z');
  return runtimeDay(parsed.subtract(const Duration(days: 1)));
}

/// The next aligned sample boundary at or after [time].
DateTime nextRuntimeSampleBoundary(DateTime time) {
  final ms = time.toUtc().millisecondsSinceEpoch;
  final step = runtimeSampleSeconds * 1000;
  final next = ((ms + step - 1) ~/ step) * step;
  return DateTime.fromMillisecondsSinceEpoch(next, isUtc: true);
}

final class _TrackedWorld {
  _TrackedWorld(this.key, this.worldId, this.game, this.instance);

  final String key;
  final String worldId;
  final String? game;
  final WorldInstance instance;
}

/// Samples a [WorldSupervisor] for runtime analytics.
final class RuntimeSampler {
  RuntimeSampler({
    required WorldSupervisor supervisor,
    String? boot,
    DateTime Function()? now,
    this.sampleSeconds = runtimeSampleSeconds,
    // The public parameter is named `supervisor:`; the field is private, so
    // an initializing formal is not possible without exposing it.
    // ignore: prefer_initializing_formals
  }) : _supervisor = supervisor,
       boot = boot ?? _randomBoot(),
       _now = now ?? DateTime.now;

  final WorldSupervisor _supervisor;

  /// Random 128-bit ID of this runtime process. A restart gets a new one,
  /// and the AppView keeps one current boot per source.
  final String boot;

  final DateTime Function() _now;
  final int sampleSeconds;

  final _worlds = <String, _TrackedWorld>{};
  final _keys = <String, List<int>>{}; // day -> 32-byte secret

  /// Accounts observed since the previous sample, per day: raw DID -> the
  /// games it was observed in. A DID may be in more than one game at once,
  /// and is counted once for each; an observation in a World with no catalog
  /// game adds no game, so the account still counts installation-wide.
  final _pendingAccounts = <String, Map<String, Set<String>>>{};

  /// Worlds observed since the previous sample, per day: world ID -> the
  /// game it was serving when it was observed. A World may be destroyed
  /// before the sample is taken, so its game has to be captured at
  /// observation time rather than read from [_worlds] later.
  final _pendingWorlds = <String, Map<String, String?>>{}; // day -> id -> game

  String? _lastEmittedDay;

  /// The day whose closing snapshot has already been emitted. Kept apart
  /// from [_lastEmittedDay] so that a second sample before the new day's
  /// secret arrives does not close the old day twice.
  String? _closedDay;
  int _seq = 0;
  bool _attached = false;

  /// Snapshots produced so far, for tests and logging.
  int get sequence => _seq;

  /// Whether [day] has a secret to derive keys from.
  bool hasKeyFor(String day) => _keys.containsKey(day);

  /// Installs the sampler on the supervisor: existing and future Worlds get
  /// a peer observer, so a join between two samples is still carried.
  void attach() {
    if (_attached) return;
    _attached = true;
    for (final world in _supervisor.worlds) {
      _track(world);
    }
    _supervisor.onWorldAdded = _track;
  }

  void _track(SupervisedWorld world) {
    if (identical(_worlds[world.key]?.instance, world.instance)) return;
    final tracked = _TrackedWorld(
      world.key,
      world.worldId ?? world.key,
      world.game,
      world.instance,
    );
    _worlds[world.key] = tracked;
    world.instance.onPeerPresence = (peer, presence) {
      if (presence == PeerPresence.detached) return;
      final day = runtimeDay(_now());
      _pendingWorlds.putIfAbsent(day, () => {}).putIfAbsent(
        tracked.worldId,
        () => tracked.game,
      );
      final identity = peer.identity;
      if (identity != null) {
        final games = _pendingAccounts
            .putIfAbsent(day, () => {})
            .putIfAbsent(identity, () => <String>{});
        final game = tracked.game;
        if (game != null) games.add(game);
      }
    };
  }

  /// Merges the day secrets the AppView issued (`YYYY-MM-DD` -> base64 of
  /// 32 bytes). Malformed entries are ignored, never partially used.
  void setDayKeys(Map<String, String> keysByDay) {
    for (final entry in keysByDay.entries) {
      if (_keys.containsKey(entry.key)) continue;
      try {
        final bytes = base64.decode(entry.value);
        if (bytes.length != 32) continue;
        if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(entry.key)) continue;
        _keys[entry.key] = bytes;
      } on FormatException {
        continue;
      }
    }
    _pruneKeys();
  }

  /// Drops secrets older than the correction window: the previous day is
  /// kept so a snapshot taken just after midnight can still be keyed for
  /// the day that closed, and nothing older is ever useful.
  void _pruneKeys() {
    if (_keys.isEmpty) return;
    final latest = _keys.keys.reduce((a, b) => a.compareTo(b) >= 0 ? a : b);
    final keep = _previousDay(latest);
    _keys.removeWhere((day, _) => day.compareTo(keep) < 0);
    _pendingAccounts.removeWhere((day, _) => day.compareTo(keep) < 0);
    _pendingWorlds.removeWhere((day, _) => day.compareTo(keep) < 0);
  }

  /// Produces the snapshots due at [at] (UTC). Normally one; at UTC midnight
  /// two, the first closing the day that just ended under its own secret
  /// and the second opening the new day. Returns none while no secret for
  /// the day is known: observations are held, not dropped, until one is.
  List<Map<String, Object?>> takeSnapshots(DateTime at) {
    final utc = at.toUtc();
    final day = runtimeDay(utc);
    final out = <Map<String, Object?>>[];
    final last = _lastEmittedDay;
    if (last != null &&
        last != _closedDay &&
        last.compareTo(day) < 0 &&
        last == _previousDay(day) &&
        _keys.containsKey(last)) {
      final midnight = DateTime.utc(utc.year, utc.month, utc.day);
      out.add(_snapshot(midnight, last));
      _closedDay = last;
    }
    if (!_keys.containsKey(day)) {
      // Still close yesterday if we could, and hold today's observations.
      return out;
    }
    out.add(_snapshot(utc, day));
    _lastEmittedDay = day;
    _pruneKeys();
    return out;
  }

  Map<String, Object?> _snapshot(DateTime at, String day) {
    final key = _keys[day]!;
    // Worlds destroyed since the last sample leave the map; their pending
    // "used" markers remain and are still emitted below.
    _worlds.removeWhere((_, tracked) => tracked.instance.closed);

    final worldIdKey = <String, String>{};
    String worldKeyFor(String worldId) =>
        worldIdKey.putIfAbsent(worldId, () => _derive(key, 'world', worldId));

    final worldsById =
        <String, ({String? game, int connected, int reserved, int capacity})>{};
    final connectedAccounts = <String>{};
    // Account keys connected now, grouped by the game they are connected in.
    // An account in two Worlds of the same game is one key there; in two
    // different games it appears in both, which is the definition the design
    // names.
    final accountGames = <String, Set<String>>{};
    void markAccount(String accountKey, String? game) {
      connectedAccounts.add(accountKey);
      if (game != null) {
        accountGames.putIfAbsent(game, () => <String>{}).add(accountKey);
      }
    }
    // Worlds used during the day, keyed by their derived key: the game the
    // World was serving, so the AppView can attribute a per-game figure.
    // A World seen both live and in the pending delta keeps a game if either
    // observation had one.
    final usedWorlds = <String, String?>{};
    void markUsed(String worldKey, String? game) {
      if (!usedWorlds.containsKey(worldKey)) {
        usedWorlds[worldKey] = game;
      } else if (usedWorlds[worldKey] == null && game != null) {
        usedWorlds[worldKey] = game;
      }
    }
    var connected = 0;
    var reserved = 0;
    var capacity = 0;

    final live = _worlds.values.toList()
      ..sort((a, b) => a.worldId.compareTo(b.worldId));
    for (final tracked in live) {
      final instance = tracked.instance;
      var connectedHere = 0;
      for (final peer in instance.peers) {
        final transport = peer.transport;
        if (transport == null || !transport.open) continue;
        connectedHere++;
        final identity = peer.identity;
        if (identity != null) {
          markAccount(_derive(key, 'account', identity), tracked.game);
        }
      }
      final reservedHere = instance.peerCount - connectedHere;
      final worldKey = worldKeyFor(tracked.worldId);
      connected += connectedHere;
      reserved += reservedHere;
      capacity += instance.module.capacity;
      if (connectedHere > 0) markUsed(worldKey, tracked.game);
      final current = worldsById[worldKey];
      worldsById[worldKey] = (
        game: current?.game ?? tracked.game,
        connected: (current?.connected ?? 0) + connectedHere,
        reserved: (current?.reserved ?? 0) + reservedHere,
        capacity: (current?.capacity ?? 0) + instance.module.capacity,
      );
    }

    // Deltas: observations since the previous snapshot for this day. A visit
    // that began and ended between two samples is in here.
    final seen = <String>{};
    // Game attribution for the accounts seen between samples: the same shape
    // as for the connected ones, so a short visit counts per game too.
    final seenGames = <String, Set<String>>{};
    for (final entry
        in (_pendingAccounts.remove(day) ?? const <String, Set<String>>{})
            .entries) {
      final accountKey = _derive(key, 'account', entry.key);
      seen.add(accountKey);
      for (final game in entry.value) {
        seenGames.putIfAbsent(game, () => <String>{}).add(accountKey);
      }
    }
    for (final entry
        in (_pendingWorlds.remove(day) ?? const <String, String?>{}).entries) {
      markUsed(worldKeyFor(entry.key), entry.value);
    }

    final accounts = (connectedAccounts.toList()..sort());
    final seenList = (seen.toList()..sort());
    final usedKeys = (usedWorlds.keys.toList()..sort());
    var truncated = worldsById.length > runtimeMaxWorldKeys;
    List<String> capped(List<String> list, int max) {
      if (list.length <= max) return list;
      truncated = true;
      return list.sublist(0, max);
    }

    final used = capped(usedKeys, runtimeMaxWorldKeys);
    // `used` stays a plain list of World keys so an AppView that predates
    // per-game attribution still reads it. `usedGames` is additive: the game
    // each used World was serving, keyed by the same derived World key, only
    // where one was known. Keys beyond the cap are already dropped above.
    final usedGames = <String, String>{
      for (final entry in usedWorlds.entries)
        if (entry.value != null && used.contains(entry.key))
          entry.key: entry.value!,
    };

    final accountsOut = capped(accounts, runtimeMaxAccountKeys);
    final seenOut = capped(seenList, runtimeMaxAccountKeys);

    // `accounts` and `seen` stay flat lists so an AppView that predates
    // per-game account attribution still reads them. `accountGames` is
    // additive: game URI -> the account keys connected in that game now and
    // the keys observed there since the previous sample. Keys beyond the
    // caps are dropped here too, so the per-game lists never name a key the
    // flat lists omit.
    final accountKeys = accountsOut.toSet();
    final seenSet = seenOut.toSet();
    final gameNames = <String>{
      ...accountGames.keys,
      ...seenGames.keys,
    }.toList()..sort();
    final accountGamesOut = <String, Map<String, List<String>>>{};
    for (final game in gameNames) {
      final connectedInGame =
          (accountGames[game] ?? const <String>{})
              .where(accountKeys.contains)
              .toList()
            ..sort();
      final seenInGame =
          (seenGames[game] ?? const <String>{})
              .where(seenSet.contains)
              .toList()
            ..sort();
      if (connectedInGame.isEmpty && seenInGame.isEmpty) continue;
      accountGamesOut[game] = {
        'connected': connectedInGame,
        'seen': seenInGame,
      };
    }

    _seq++;
    return {
      'v': runtimeSampleVersion,
      'boot': boot,
      'seq': _seq,
      'at': at.toIso8601String(),
      'day': day,
      'connected': connected,
      'reserved': reserved,
      'capacity': capacity,
      'accounts': accountsOut,
      'seen': seenOut,
      'worlds': [
        for (final entry in worldsById.entries.take(runtimeMaxWorldKeys))
          {
            'id': entry.key,
            'game': ?entry.value.game,
            'connected': entry.value.connected,
            'reserved': entry.value.reserved,
            'capacity': entry.value.capacity,
          },
      ],
      'used': used,
      if (usedGames.isNotEmpty) 'usedGames': usedGames,
      if (accountGamesOut.isNotEmpty) 'accountGames': accountGamesOut,
      if (accountGamesOut.isNotEmpty) 'accountGames': accountGamesOut,
      if (truncated) 'truncated': true,
    };
  }

  /// 16 hex bytes of `HMAC-SHA256(daySecret, "<domain>\n<value>")`.
  static String _derive(List<int> key, String domain, String value) {
    final mac = Hmac(
      sha256,
      key,
    ).convert(utf8.encode('devolve.analytics.$domain.v1\n$value')).bytes;
    final buffer = StringBuffer();
    for (var i = 0; i < 16; i++) {
      buffer.write(mac[i].toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }

  static String _randomBoot() {
    final rng = Random.secure();
    return List.generate(
      16,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }
}

/// Whether [boot] is a well-formed boot ID (32 lowercase hex).
bool validRuntimeBoot(String boot) => _bootId.hasMatch(boot);
