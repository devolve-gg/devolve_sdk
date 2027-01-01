import 'dart:convert';

import '../directory.dart';

/// What the catalog currently holds, counted with the directory's own rules.
///
/// These are exact counts over the index, not samples. "Published" means
/// accepted by this AppView and not removed or blocked; "listed" is the
/// public-feed subset (not soft-hidden). The operator's totals therefore
/// agree with the public directory by construction, because they are the
/// same predicates.
///
/// Soft-hidden games count as published: a curation choice is not a takedown.
final class CatalogSnapshot {
  CatalogSnapshot._({
    required this.at,
    required this.published,
    required this.listed,
    required this.publishers,
    required this.activePublicWorlds,
    required this.worldCapacity,
    required this.eligibleUris,
    required this.eligibleDids,
  });

  /// Counts the eligible set right now.
  factory CatalogSnapshot.take(GameDirectory directory) {
    final db = directory.db;
    final now = directory.now().toUtc().toIso8601String();
    final eligible = <String>[];
    final dids = <String>{};
    final hidden = <String>{};
    for (final row in db.select(
      'SELECT uri, did FROM hub_games WHERE gone=0',
    )) {
      final uri = row['uri'] as String;
      final did = row['did'] as String;
      if (!directory.isEligible(uri, did)) continue;
      eligible.add(uri);
      dids.add(did);
    }
    for (final row in db.select(
      'SELECT game_uri FROM feed_curation WHERE hidden=1',
    )) {
      hidden.add(row['game_uri'] as String);
    }
    final listed = eligible.where((uri) => !hidden.contains(uri)).length;

    // The same predicate `GameDirectory.sessions()` applies, with the
    // expiry pruning it does on read.
    var worlds = 0, capacity = 0;
    final open = db.select(
      "SELECT game_uri, capacity FROM hub_sessions "
      "WHERE (expires_at IS NULL OR expires_at > ?) AND listed = 1 AND status = 'active'",
      [now],
    );
    for (final row in open) {
      final gameUri = row['game_uri'] as String;
      if (!eligible.contains(gameUri)) continue;
      worlds++;
      capacity += row['capacity'] as int;
    }

    return CatalogSnapshot._(
      at: directory.now().toUtc(),
      published: eligible.length,
      listed: listed,
      publishers: dids.length,
      activePublicWorlds: worlds,
      worldCapacity: capacity,
      eligibleUris: eligible,
      eligibleDids: dids.toList(),
    );
  }

  final DateTime at;

  /// Eligible catalog URIs: accepted, not removed, not blocked.
  final int published;

  /// Published games that are not soft-hidden.
  final int listed;

  /// Distinct publisher DIDs over the published set.
  final int publishers;

  /// Public, open-or-full, unexpired Worlds for published games.
  final int activePublicWorlds;

  /// Sum of those Worlds' capacity.
  final int worldCapacity;

  /// The eligible URIs, for first-seen bookkeeping.
  final List<String> eligibleUris;

  /// The eligible publisher DIDs, for first-seen bookkeeping.
  final List<String> eligibleDids;

  Map<String, dynamic> toJson() => {
    'at': at.toIso8601String(),
    'publishedGames': published,
    'listedGames': listed,
    'publishers': publishers,
    'activePublicWorlds': activePublicWorlds,
    'worldCapacity': worldCapacity,
  };

  @override
  String toString() => jsonEncode(toJson());
}
