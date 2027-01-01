import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

/// A catalog transition, recorded next to the directory write that caused it.
///
/// The row is inserted on the directory's own connection in the same
/// synchronous call as the `hub_games` change, so a catalog change and its
/// record cannot diverge. [CatalogRollup] drains it by [seq] into
/// `analytics.db`; the drain is idempotent, so a row may be read twice but
/// never applied twice.
///
/// Rows hold only public catalog data: the catalog URI, the publisher DID
/// and the build reference. They are pruned once applied.
final class CatalogOutbox {
  CatalogOutbox._(this._db);

  /// Creates the table if needed.
  static CatalogOutbox attach(Database db) {
    db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_outbox (
        seq         INTEGER PRIMARY KEY AUTOINCREMENT,
        observed_at TEXT NOT NULL,
        kind        TEXT NOT NULL CHECK (kind IN (
                      'publish', 'unpublish', 'update_build', 'update_other', 'block')),
        uri         TEXT NOT NULL,
        did         TEXT NOT NULL,
        old_build   TEXT,
        new_build   TEXT
      )
    ''');
    db.execute(
      'CREATE INDEX IF NOT EXISTS analytics_outbox_did ON analytics_outbox (did)',
    );
    return CatalogOutbox._(db);
  }

  final Database _db;

  /// The kind of transition.
  ///
  /// - `publish`: the game became eligible (first listing, or a revival
  ///   after unpublish).
  /// - `unpublish`: the record was deleted at its repository.
  /// - `update_build`: the validated build reference changed.
  /// - `update_other`: any other change to an eligible listing.
  /// - `block`: the operator removed the game (by DID or URI).
  static const publish = 'publish';
  static const unpublish = 'unpublish';
  static const updateBuild = 'update_build';
  static const updateOther = 'update_other';
  static const block = 'block';

  /// Records one transition.
  void note({
    required DateTime observedAt,
    required String kind,
    required String uri,
    required String did,
    String? oldBuild,
    String? newBuild,
  }) {
    _db.execute(
      'INSERT INTO analytics_outbox (observed_at, kind, uri, did, old_build, new_build) '
      'VALUES (?, ?, ?, ?, ?, ?)',
      [
        observedAt.toUtc().toIso8601String(),
        kind,
        uri,
        did,
        oldBuild,
        newBuild,
      ],
    );
  }

  /// Reads up to [limit] rows after [afterSeq], in order.
  List<CatalogTransition> readAfter(int? afterSeq, {int limit = 500}) {
    final rows = _db.select(
      'SELECT seq, observed_at, kind, uri, did, old_build, new_build '
      'FROM analytics_outbox WHERE seq > ? ORDER BY seq LIMIT ?',
      [afterSeq ?? 0, limit],
    );
    return [
      for (final row in rows)
        (
          seq: row['seq'] as int,
          observedAt: DateTime.parse(row['observed_at'] as String),
          kind: row['kind'] as String,
          uri: row['uri'] as String,
          did: row['did'] as String,
          oldBuild: row['old_build'] as String?,
          newBuild: row['new_build'] as String?,
        ),
    ];
  }

  /// The newest sequence, or null when empty.
  int? get lastSeq {
    final rows = _db.select('SELECT MAX(seq) AS s FROM analytics_outbox');
    final s = rows.first['s'];
    return s as int?;
  }

  /// Removes rows up to and including [seq].
  void pruneThrough(int seq) {
    _db.execute('DELETE FROM analytics_outbox WHERE seq <= ?', [seq]);
  }

  /// The build reference as stored: `{"uri":…,"cid":…}`, or null when the
  /// listing has none (external listings never have a release series).
  static String? encodeBuild(({String uri, String cid})? build) =>
      build == null ? null : jsonEncode({'uri': build.uri, 'cid': build.cid});

  /// The build reference of a mirrored catalog record, or null.
  static ({String uri, String cid})? buildOf(Map<String, dynamic> record) {
    final raw = record['build'];
    if (raw is! Map) return null;
    final uri = raw['uri'], cid = raw['cid'];
    if (uri is! String || cid is! String) return null;
    return (uri: uri, cid: cid);
  }

  /// Whether two stored build references name the same build.
  static bool sameBuild(String? a, String? b) => a == b;
}

/// One row of the outbox, as read.
typedef CatalogTransition = ({
  int seq,
  DateTime observedAt,
  String kind,
  String uri,
  String did,
  String? oldBuild,
  String? newBuild,
});
