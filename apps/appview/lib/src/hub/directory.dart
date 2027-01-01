/// The games hub's directory index: what the node keeps about the catalog
/// records it has seen on the firehose, and the one activity feed.
///
/// Nothing here is the catalog — the records are, in the developers'
/// repositories. The index mirrors each `gg.devolve.game.catalog`
/// record (so the hub page can list games without resolving every DID),
/// keeps a tombstone when a record is deleted (the game disappears from
/// listings; a re-publish at the same key revives it in place), and turns
/// catalog changes, `gg.devolve.game.activity` envelopes into one chronological activity list.
library;

import 'dart:convert';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:devolve_worlds/devolve_worlds.dart';

import 'package:unorm_dart/unorm_dart.dart' as unicode;

import 'analytics/catalog_outbox.dart';
import 'analytics/catalog_snapshot.dart';
import 'firehose.dart';

export 'firehose.dart' show FirehoseCommit, FirehoseSink;

/// `at://<did>/gg.devolve.game.catalog/<tid-or-reverse-domain>`.
final catalogUriPattern = RegExp(
  r'^at://did:[a-z]+:[A-Za-z0-9.%:_-]+/gg\.devolve\.game\.catalog/'
  '$gameKeyPatternSource\$',
);

/// AT Protocol collection for live multiplayer sessions / lobbies.
const sessionCollection = worldCollection;

/// Canonical ASCII slug shared by friendly routes and announcements.
String slugifyGameName(String name) => unicode
    .nfkd(name)
    .replaceAll(RegExp(r'[\u0300-\u036f]'), '')
    .toLowerCase()
    .replaceAll(RegExp(r'[^a-z0-9]+'), '-')
    .replaceAll(RegExp(r'^-+|-+$'), '');

String _gameSlug(String name, String rkey) {
  final slug = slugifyGameName(name);
  return slug.isEmpty ? rkey : slug;
}

/// One listed game, as the API and the hub page shape it.
final class DirectoryGame {
  const DirectoryGame({
    required this.did,
    required this.rkey,
    required this.uri,
    required this.cid,
    required this.record,
    required this.iconCid,
    required this.source,
    required this.indexedAt,
    this.boost = 0,
  });

  final String did, rkey, uri, cid;
  final Map<String, dynamic> record;
  final String? iconCid;
  final int boost;

  String get name => record['name'] as String? ?? '';

  /// The PDS the record was seen on (its blobs are fetched there).
  final String source;
  final DateTime indexedAt;

  Map<String, dynamic> toJson({int playingNow = 0, String? authorityDid}) => {
    'did': did,
    'rkey': rkey,
    'uri': uri,
    'cid': cid,
    'record': record,
    'name': record['name'],
    'iconUrl': ?_blobUrl(iconCid),
    'screenshots': [
      for (final shot in record['screenshots'] as List? ?? const [])
        if (shot is Map && shot['ref'] is Map)
          _blobUrl((shot['ref'] as Map)[r'$link'] as String?),
    ],
    'playingNow': playingNow,
    'authorityDid': ?authorityDid,
    if (boost != 0) 'boost': boost,
    'indexedAt': indexedAt.toUtc().toIso8601String(),
  };

  Map<String, dynamic> card() => {
    'uri': uri,
    'did': did,
    'iconUrl': ?(_cardImage() ?? _blobUrl(iconCid) ?? _firstScreenshot()),
    'record': {
      for (final key in const [
        'name',
        'tagline',
        'playUrl',
        'spectateUrl',
        'tags',
        'players',
      ])
        key: ?record[key],
    },
  };

  String? _cardImage() {
    final image = record['cardImage'];
    if (image is! Map || image['ref'] is! Map) return null;
    final cid = image['ref'][r'$link'];
    return validBlobCid(cid) ? _blobUrl(cid as String) : null;
  }

  String? _firstScreenshot() {
    final shot = (record['screenshots'] as List?)?.firstOrNull;
    if (shot is! Map || shot['ref'] is! Map) return null;
    return _blobUrl(shot['ref'][r'$link'] as String?);
  }

  String? _blobUrl(String? cid) => cid == null
      ? null
      : '$source/xrpc/com.atproto.sync.getBlob?did=${Uri.encodeComponent(did)}&cid=$cid';
}

final class GameDirectory implements FirehoseSink {
  GameDirectory(
    this.db, {
    this.source = '',
    DateTime Function()? now,
    this.maxSessionTtl = const Duration(hours: 2),
    this.maxWorldsPerDid = 5,
    this.blockedDids = const {},
    this.blockedGames = const {},
    this.isDidBlocked,
    this.isGameBlocked,
    this.authorityDid,
    this.verifiedHandle,
    this.allowPrivateNetwork = false,
    this.maxAnnouncementCommitAge = const Duration(minutes: 15),
    this.onNewGameQueued,
  }) : _outbox = CatalogOutbox.attach(db),
       _now = now ?? DateTime.now {
    db.execute('''
      CREATE TABLE IF NOT EXISTS hub_games (
        seq         INTEGER PRIMARY KEY AUTOINCREMENT,
        did         TEXT NOT NULL,
        rkey        TEXT NOT NULL,
        uri         TEXT NOT NULL,
        cid         TEXT,
        record      TEXT,
        slug        TEXT NOT NULL DEFAULT '',
        tags        TEXT NOT NULL DEFAULT '[]',
        icon_cid    TEXT,
        source      TEXT NOT NULL,
        updated_at  TEXT,
        indexed_at  TEXT NOT NULL,
        gone        INTEGER NOT NULL DEFAULT 0,
        UNIQUE (did, rkey)
      );
      CREATE INDEX IF NOT EXISTS hub_games_listed ON hub_games (gone, seq);
      CREATE TABLE IF NOT EXISTS hub_game_tags (
        did    TEXT NOT NULL,
        rkey   TEXT NOT NULL,
        tag    TEXT NOT NULL,
        PRIMARY KEY (did, rkey, tag)
      );
      CREATE INDEX IF NOT EXISTS hub_game_tags_tag ON hub_game_tags (tag);
      CREATE TABLE IF NOT EXISTS hub_activity (
        seq         INTEGER PRIMARY KEY AUTOINCREMENT,
        at          TEXT NOT NULL,
        kind        TEXT NOT NULL,
        title       TEXT NOT NULL,
        detail      TEXT,
        players     TEXT NOT NULL DEFAULT '[]',
        uri         TEXT NOT NULL UNIQUE,
        game_uri    TEXT,
        game_name   TEXT,
        spectate_url TEXT
      );
      CREATE TABLE IF NOT EXISTS hub_firehose (
        source      TEXT PRIMARY KEY,
        cursor      INTEGER NOT NULL,
        updated_at  TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS hub_sessions (
        did         TEXT NOT NULL,
        rkey        TEXT NOT NULL,
        uri         TEXT NOT NULL UNIQUE,
        cid         TEXT NOT NULL,
        game_uri    TEXT NOT NULL,
        world_uri   TEXT,
        endpoint    TEXT,
        template    TEXT,
        capacity    INTEGER NOT NULL,
        listed      INTEGER NOT NULL,
        hosting     TEXT,
        status      TEXT NOT NULL,
        label       TEXT,
        config_json TEXT,
        created_at  TEXT NOT NULL,
        expires_at  TEXT,
        indexed_at  TEXT NOT NULL,
        PRIMARY KEY (did, rkey)
      );
      CREATE INDEX IF NOT EXISTS hub_sessions_open
        ON hub_sessions (listed, status, game_uri, expires_at);
      CREATE TABLE IF NOT EXISTS feed_curation (
        game_uri   TEXT PRIMARY KEY,
        boost      INTEGER NOT NULL DEFAULT 0,
        hidden     INTEGER NOT NULL DEFAULT 0,
        note       TEXT NOT NULL DEFAULT '',
        updated_at INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS hub_announcements (
        uri          TEXT PRIMARY KEY,
        did          TEXT NOT NULL,
        rkey         TEXT NOT NULL,
        first_seen   TEXT NOT NULL,
        announced_at TEXT,
        post_uri     TEXT,
        attempts     INTEGER NOT NULL DEFAULT 0,
        next_attempt TEXT NOT NULL,
        last_error   TEXT
      );
      CREATE INDEX IF NOT EXISTS hub_announcements_pending
        ON hub_announcements (announced_at, next_attempt, first_seen);
    ''');
    final sessionCols = db
        .select('PRAGMA table_info(hub_sessions)')
        .map((r) => r['name'] as String)
        .toSet();
    if (!sessionCols.contains('listed')) {
      db.execute('''
        DROP TABLE hub_sessions;
        CREATE TABLE hub_sessions (
          did         TEXT NOT NULL,
          rkey        TEXT NOT NULL,
          uri         TEXT NOT NULL UNIQUE,
          cid         TEXT NOT NULL,
          game_uri    TEXT NOT NULL,
          world_uri   TEXT,
          endpoint    TEXT,
          template    TEXT,
          capacity    INTEGER NOT NULL,
          listed      INTEGER NOT NULL,
          hosting     TEXT,
          status      TEXT NOT NULL,
          label       TEXT,
          created_at  TEXT NOT NULL,
          expires_at  TEXT,
          indexed_at  TEXT NOT NULL,
          PRIMARY KEY (did, rkey)
        );
        CREATE INDEX hub_sessions_open
          ON hub_sessions (listed, status, game_uri, expires_at);
      ''');
    } else {
      if (!sessionCols.contains('hosting')) {
        db.execute('ALTER TABLE hub_sessions ADD COLUMN hosting TEXT');
      }
      if (!sessionCols.contains('config_json')) {
        db.execute('ALTER TABLE hub_sessions ADD COLUMN config_json TEXT');
      }
    }
    db.execute('SAVEPOINT game_slug_index');
    try {
      if (!db
          .select('PRAGMA table_info(hub_games)')
          .any((r) => r['name'] == 'slug')) {
        db.execute(
          "ALTER TABLE hub_games ADD COLUMN slug TEXT NOT NULL DEFAULT ''",
        );
      }
      // split-store imports older rows by column name after creating the schema.
      for (final row in db.select(
        r"SELECT did, rkey, json_extract(record, '$.name') AS name FROM hub_games WHERE gone=0 AND slug=''",
      )) {
        final key = row['rkey'] as String;
        db.execute('UPDATE hub_games SET slug=? WHERE did=? AND rkey=?', [
          _gameSlug(row['name'] as String, key),
          row['did'],
          key,
        ]);
      }
      db.execute(
        'CREATE INDEX IF NOT EXISTS hub_games_slug ON hub_games(did, slug, updated_at DESC) WHERE gone=0',
      );
      _indexFeed();
      db.execute('RELEASE game_slug_index');
    } catch (_) {
      db.execute('ROLLBACK TO game_slug_index');
      db.execute('RELEASE game_slug_index');
      rethrow;
    }
  }

  // Maintain the sort keys in the same transaction as curation. Ordering
  // by a LEFT JOIN expression otherwise sorts all listed games on every read.
  void _indexFeed() {
    final migrate = !db
        .select('PRAGMA table_info(hub_games)')
        .any((r) => r['name'] == 'feed_boost');
    if (migrate) {
      db.execute('''
        ALTER TABLE hub_games ADD COLUMN feed_boost INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE hub_games ADD COLUMN feed_hidden INTEGER NOT NULL DEFAULT 0;
        UPDATE hub_games SET
          feed_boost=(SELECT boost FROM feed_curation WHERE game_uri=uri),
          feed_hidden=(SELECT hidden FROM feed_curation WHERE game_uri=uri)
          WHERE uri IN (SELECT game_uri FROM feed_curation);
      ''');
    }
    db.execute('''
      CREATE INDEX IF NOT EXISTS hub_games_rank ON hub_games(gone,feed_hidden,feed_boost DESC,seq DESC);
      CREATE INDEX IF NOT EXISTS hub_games_uri ON hub_games(uri);
      CREATE TRIGGER IF NOT EXISTS hub_game_rank_insert AFTER INSERT ON hub_games
      WHEN EXISTS (SELECT 1 FROM feed_curation WHERE game_uri=NEW.uri)
      BEGIN
        UPDATE hub_games SET
          feed_boost=(SELECT boost FROM feed_curation WHERE game_uri=NEW.uri),
          feed_hidden=(SELECT hidden FROM feed_curation WHERE game_uri=NEW.uri)
          WHERE seq=NEW.seq;
      END;
      CREATE TRIGGER IF NOT EXISTS hub_rank_insert AFTER INSERT ON feed_curation BEGIN
        UPDATE hub_games SET feed_boost=NEW.boost, feed_hidden=NEW.hidden WHERE uri=NEW.game_uri;
      END;
      CREATE TRIGGER IF NOT EXISTS hub_rank_update AFTER UPDATE ON feed_curation BEGIN
        UPDATE hub_games SET feed_boost=0, feed_hidden=0 WHERE uri=OLD.game_uri AND OLD.game_uri<>NEW.game_uri;
        UPDATE hub_games SET feed_boost=NEW.boost, feed_hidden=NEW.hidden WHERE uri=NEW.game_uri;
      END;
      CREATE TRIGGER IF NOT EXISTS hub_rank_delete AFTER DELETE ON feed_curation BEGIN
        UPDATE hub_games SET feed_boost=0, feed_hidden=0 WHERE uri=OLD.game_uri;
      END;
    ''');
  }

  String? catalogCid(String uri) =>
      db.select('SELECT cid FROM hub_games WHERE uri=? AND gone=0 LIMIT 1', [
            uri,
          ]).firstOrNull?['cid']
          as String?;

  Iterable<String> listedUris(List<String> uris) {
    if (uris.isEmpty) return const [];
    final marks = List.filled(uris.length, '?').join(',');
    return db
        .select(
          'SELECT uri FROM hub_games WHERE uri IN ($marks) AND gone=0 AND feed_hidden=0',
          uris,
        )
        .map((row) => row['uri'] as String);
  }

  final Future<String?> Function(DirectoryGame game)? authorityDid;
  final Database db;
  final DateTime Function() _now;
  final CatalogOutbox _outbox;

  /// The catalog's current eligible set, for analytics and reconciliation.
  CatalogSnapshot catalogSnapshot() => CatalogSnapshot.take(this);

  /// Transitions recorded since the directory opened, newest last. Drained
  /// by the analytics rollup; exposed for tests and operators.
  CatalogOutbox get outbox => _outbox;

  /// Where the records this directory indexes were seen (the firehose's
  /// PDS origin): where their blobs are fetched from, and the name the
  /// firehose cursor is kept under.
  final String source;
  final Duration maxSessionTtl;
  final int maxWorldsPerDid;
  final Set<String> blockedDids;
  final Set<String> blockedGames;
  final bool Function(String did)? isDidBlocked;
  final bool Function(String gameUri)? isGameBlocked;
  final bool allowPrivateNetwork;

  /// Optional bidirectional DID -> verified handle lookup used to enforce
  /// handle ownership on reverse-domain catalog game keys.
  final Future<String?> Function(String did)? verifiedHandle;
  final Duration maxAnnouncementCommitAge;
  void Function()? onNewGameQueued;

  /// The directory's clock; exposed so analytics and tests can reason about
  /// the same instant the directory does.
  DateTime now() => _now();

  /// Whether a catalog URI is eligible: accepted (not tombstoned, which the
  /// caller has already checked), not blocked by DID or by URI.
  bool isEligible(String uri, String did) =>
      !_didBlocked(did) && !_gameBlocked(uri);

  /// Whether [game] is a currently eligible listing whose validated build
  /// reference has the record CID [cid]. The play-event collector accepts
  /// a report only when this is true: it counts published catalog launches,
  /// and a report for a build the catalog no longer names is stale.
  bool isPublishedBuild(String game, String cid) {
    final rows = db.select(
      'SELECT did, record FROM hub_games WHERE uri=? AND gone=0',
      [game],
    );
    if (rows.isEmpty) return false;
    if (!isEligible(game, rows.first['did'] as String)) return false;
    final build = CatalogOutbox.buildOf(
      _decodeRecord(rows.first['record'] as String?),
    );
    return build != null && build.cid == cid;
  }

  bool _didBlocked(String did) =>
      blockedDids.contains(did) || (isDidBlocked?.call(did) ?? false);

  bool _gameBlocked(String gameUri) =>
      blockedGames.contains(gameUri) || (isGameBlocked?.call(gameUri) ?? false);

  bool launchBlocked(String did, String rkey) =>
      _didBlocked(did) || _gameBlocked('at://$did/$catalogCollection/$rkey');

  /// Immediately removes all indexed catalog, session, and activity rows for
  /// a newly blocked DID.
  void purgeBlockedDid(String did) {
    _noteBlocked(did, null);
    db.execute('DELETE FROM hub_game_tags WHERE did=?', [did]);
    db.execute('DELETE FROM hub_games WHERE did=?', [did]);
    db.execute('DELETE FROM hub_sessions WHERE did=?', [did]);
    db.execute('DELETE FROM hub_activity WHERE uri LIKE ?', ['at://$did/%']);
    db.execute(
      'DELETE FROM hub_announcements WHERE did=? AND announced_at IS NULL',
      [did],
    );
  }

  /// Immediately removes all indexed catalog, session, and activity rows for
  /// a newly blocked game URI.
  void purgeBlockedGame(String gameUri) {
    _noteBlocked(null, gameUri);
    final rows = db.select('SELECT did, rkey FROM hub_games WHERE uri=?', [
      gameUri,
    ]);
    for (final row in rows) {
      db.execute('DELETE FROM hub_game_tags WHERE did=? AND rkey=?', [
        row['did'],
        row['rkey'],
      ]);
    }
    db.execute('DELETE FROM hub_games WHERE uri=?', [gameUri]);
    db.execute('DELETE FROM hub_sessions WHERE game_uri=?', [gameUri]);
    db.execute('DELETE FROM hub_activity WHERE game_uri=?', [gameUri]);
    db.execute(
      'DELETE FROM hub_announcements WHERE uri=? AND announced_at IS NULL',
      [gameUri],
    );
  }

  /// Records a `block` transition for every game the purge is about to
  /// remove, so the analytics history sees the loss even though the rows
  /// themselves are deleted rather than tombstoned. Must run before the
  /// DELETEs: afterwards there is nothing left to name. Only games that are
  /// present count: a tombstone the purge also clears was already recorded
  /// as an unpublish, and blocking it again would count the loss twice.
  void _noteBlocked(String? did, String? gameUri) {
    final at = _now().toUtc();
    final rows = did != null
        ? db.select(
            'SELECT uri, did FROM hub_games WHERE did=? AND gone=0',
            [did],
          )
        : db.select(
            'SELECT uri, did FROM hub_games WHERE uri=? AND gone=0',
            [gameUri],
          );
    for (final row in rows) {
      _outbox.note(
        observedAt: at,
        kind: CatalogOutbox.block,
        uri: row['uri'] as String,
        did: row['did'] as String,
      );
    }
  }

  // ---- FirehoseSink -------------------------------------------------------

  @override
  int? cursor() => cursorFor(source);

  int? cursorFor(String sourceKey) {
    final rows = db.select('SELECT cursor FROM hub_firehose WHERE source=?', [
      sourceKey,
    ]);
    return rows.isEmpty ? null : rows.first['cursor'] as int;
  }

  @override
  Future<void> saveCursor(int seq) => saveCursorFor(source, seq);

  Future<void> saveCursorFor(String sourceKey, int seq) async {
    db.execute(
      'INSERT INTO hub_firehose (source, cursor, updated_at) VALUES (?, ?, ?) '
      'ON CONFLICT(source) DO UPDATE SET cursor=excluded.cursor, updated_at=excluded.updated_at',
      [sourceKey, seq, _now().toUtc().toIso8601String()],
    );
  }

  /// Indexes one commit: catalog records (create/update → mirror,
  /// delete → tombstone), activity envelopes.
  /// Everything else is ignored — the feed is the network's; the hub reads
  /// what concerns it.
  @override
  Future<void> onCommit(FirehoseCommit commit) async {
    for (final op in commit.ops) {
      if (op.collection == catalogCollection && isGameKey(op.rkey)) {
        if (op.action != 'delete' && !isTid(op.rkey) && verifiedHandle != null) {
          final handle = await verifiedHandle!(commit.repo);
          if (!handleOwnsGameKey(handle, op.rkey)) continue;
        }
        _catalog(commit, op);
      } else if (op.collection == sessionCollection && isWorldRkey(op.rkey)) {
        _session(commit, op);
      } else if (op.action == 'create' &&
          _isKey(op.rkey) &&
          op.collection == activityCollection) {
        await _activity(commit, op);
      }
    }
  }

  /// A record key the index will name: short, URL- and SQL-safe.
  static bool _isKey(String key) =>
      RegExp(r'^[A-Za-z0-9_.:~-]{1,128}$').hasMatch(key) &&
      key != '.' &&
      key != '..';

  void _catalog(FirehoseCommit commit, FirehoseOp op) {
    final uri = 'at://${commit.repo}/$catalogCollection/${op.rkey}';
    if (_didBlocked(commit.repo) || _gameBlocked(uri)) {
      return;
    }
    final nowTime = _now().toUtc();
    final now = nowTime.toIso8601String();
    final before = db.select(
      'SELECT cid, record, gone FROM hub_games WHERE uri=?',
      [uri],
    );
    final known = before.isEmpty ? null : before.first;
    String? listedName;
    if (known?['record'] is String) {
      try {
        listedName =
            (jsonDecode(known!['record'] as String) as Map)['name'] as String?;
      } on FormatException {
        /* an unreadable mirror row is as good as none */
      }
    }
    if (op.action == 'delete') {
      if (known == null || known['gone'] == 1) {
        return; // nothing listed to remove
      }
      db.execute(
        'UPDATE hub_games SET gone=1, cid=NULL, record=NULL, icon_cid=NULL, updated_at=? WHERE uri=?',
        [now, uri],
      );
      db.execute('DELETE FROM hub_game_tags WHERE did=? AND rkey=?', [
        commit.repo,
        op.rkey,
      ]);
      _outbox.note(
        observedAt: nowTime,
        kind: CatalogOutbox.unpublish,
        uri: uri,
        did: commit.repo,
      );
      _insertActivity(
        at: commit.time,
        kind: 'unpublish',
        title: '${listedName ?? 'A game'} unpublished',
        uri: '$uri#unpublish-${commit.seq}',
        gameUri: uri,
        gameName: listedName,
      );
      return;
    }
    final record = op.record;
    if (record == null || op.cid == null) return; // nothing to mirror
    if (known != null && known['gone'] == 0 && known['cid'] == op.cid) {
      return; // duplicate delivery across local firehose + Jetstream
    }
    final parsed = _parse(record);
    if (parsed == null) return; // not a valid listing: never indexed
    final recordSource = commit.sourceOrigin ?? source;
    // What the listing's build reference was before this commit, when it was
    // an eligible listing. A tombstone has no record, so a revival compares
    // against nothing and is recorded as a publish, never a release.
    final oldBuild = known != null && known['gone'] == 0
        ? CatalogOutbox.buildOf(_decodeRecord(known['record'] as String?))
        : null;
    final newBuild = parsed.build;
    final wasEligible = known != null && known['gone'] == 0;
    final isPublish = !wasEligible;
    final buildChanged = !isPublish && !_sameBuild(oldBuild, newBuild);
    db.execute(
      '''
      INSERT INTO hub_games (did, rkey, uri, cid, record, slug, tags, icon_cid, source, updated_at, indexed_at, gone)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
      ON CONFLICT(did, rkey) DO UPDATE SET
        cid=excluded.cid, record=excluded.record, slug=excluded.slug, tags=excluded.tags,
        icon_cid=excluded.icon_cid, source=excluded.source,
        updated_at=excluded.updated_at, indexed_at=excluded.indexed_at, gone=0
    ''',
      [
        commit.repo,
        op.rkey,
        uri,
        op.cid,
        jsonEncode(record),
        _gameSlug(parsed.name, op.rkey),
        jsonEncode(parsed.tags),
        parsed.iconCid,
        recordSource,
        parsed.updatedAt.toUtc().toIso8601String(),
        now,
      ],
    );
    _outbox.note(
      observedAt: nowTime,
      kind: isPublish
          ? CatalogOutbox.publish
          : buildChanged
          ? CatalogOutbox.updateBuild
          : CatalogOutbox.updateOther,
      uri: uri,
      did: commit.repo,
      oldBuild: CatalogOutbox.encodeBuild(oldBuild),
      newBuild: CatalogOutbox.encodeBuild(newBuild),
    );
    db.execute('DELETE FROM hub_game_tags WHERE did=? AND rkey=?', [
      commit.repo,
      op.rkey,
    ]);
    for (final tag in parsed.tags) {
      db.execute(
        'INSERT OR IGNORE INTO hub_game_tags (did, rkey, tag) VALUES (?, ?, ?)',
        [commit.repo, op.rkey, tag],
      );
    }
    // First listing, or a revival after an unpublish: a publish. A change
    // to a listed game: an update.
    if (known == null || known['gone'] == 1) {
      _insertActivity(
        at: parsed.updatedAt,
        kind: 'publish',
        title: '${parsed.name} published',
        detail: parsed.tagline,
        uri: '$uri#publish-${commit.seq}',
        gameUri: uri,
        gameName: parsed.name,
        spectateUrl: parsed.spectateUrl?.toString(),
      );
      if (known == null) {
        final isHistorical =
            nowTime.difference(commit.time.toUtc()) > maxAnnouncementCommitAge;
        db.execute(
          '''
          INSERT OR IGNORE INTO hub_announcements
            (uri, did, rkey, first_seen, announced_at, next_attempt)
          VALUES (?, ?, ?, ?, ?, ?)
          ''',
          [
            uri,
            commit.repo,
            op.rkey,
            now,
            isHistorical ? 'historical' : null,
            now,
          ],
        );
        if (!isHistorical) {
          onNewGameQueued?.call();
        }
      }
    } else {
      _insertActivity(
        at: commit.time,
        kind: 'update',
        title: '${parsed.name} updated',
        uri: '$uri#update-${commit.seq}',
        gameUri: uri,
        gameName: parsed.name,
      );
    }
  }

  Future<void> _activity(FirehoseCommit commit, FirehoseOp op) async {
    if (_didBlocked(commit.repo)) return;
    final record = op.record;
    if (record == null) return;
    final uri = 'at://${commit.repo}/${op.collection}/${op.rkey}';
    final game = record['game'], title = record['title'], kind = record['kind'];
    if (game is! Map ||
        title is! String ||
        kind is! String ||
        kind.trim().isEmpty ||
        kind.length > 32) {
      return;
    }
    final gameUri = game['uri'];
    if (gameUri is! String || !catalogUriPattern.hasMatch(gameUri)) return;
    final parts = gameUri.substring('at://'.length).split('/');
    final gameOwner = parts.first;
    if (_gameBlocked(gameUri) || _didBlocked(gameOwner)) return;
    if (gameOwner != commit.repo) {
      final listing = this.game(gameOwner, parts.last);
      if (listing == null) return;
      final String? verifiedAuthority;
      try {
        verifiedAuthority = await authorityDid?.call(listing);
      } catch (_) {
        return;
      }
      if (verifiedAuthority != commit.repo) return;
      if (_gameBlocked(gameUri) ||
          _didBlocked(commit.repo) ||
          _didBlocked(gameOwner)) {
        return;
      }
    }
    final rawDetail = record['detail'];
    final rawAt = record['at'], rawPlayers = record['players'];
    final detail = rawDetail is String
        ? (rawDetail.length > 400 ? rawDetail.substring(0, 400) : rawDetail)
        : null;
    final safeTitle = title.length > 200 ? title.substring(0, 200) : title;
    _insertActivity(
      at: (rawAt is String ? DateTime.tryParse(rawAt) : null) ?? commit.time,
      kind: kind,
      title: safeTitle,
      detail: detail,
      players: [
        for (final did in rawPlayers is List ? rawPlayers : const [])
          if (did is String) did,
      ],
      uri: uri,
      gameUri: gameUri,
      gameName: _nameOf(gameUri),
      spectateUrl: _safeHttpsUrl(record['spectateUrl']),
    );
  }

  static String? _safeHttpsUrl(Object? raw) {
    if (raw is! String || raw.isEmpty || raw.length > 512) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    return uri.toString();
  }

  static String? _safeEndpointUrl(
    Object? raw, {
    required bool allowPrivateNetwork,
  }) {
    if (raw is! String || raw.isEmpty || raw.length > 256) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
      return null;
    }
    final allowedScheme =
        uri.scheme == 'wss' || (allowPrivateNetwork && uri.scheme == 'ws');
    if (!allowedScheme) return null;
    return uri.toString();
  }

  void _insertActivity({
    required DateTime at,
    required String kind,
    required String title,
    required String uri,
    String? detail,
    List<String> players = const [],
    String? gameUri,
    String? gameName,
    String? spectateUrl,
  }) {
    db.execute(
      '''
      INSERT INTO hub_activity (at, kind, title, detail, players, uri, game_uri, game_name, spectate_url)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(uri) DO UPDATE SET kind=excluded.kind,
        game_name=COALESCE(hub_activity.game_name, excluded.game_name)
    ''',
      [
        at.toUtc().toIso8601String(),
        kind,
        title,
        detail,
        jsonEncode(players),
        uri,
        gameUri,
        gameName,
        spectateUrl,
      ],
    );
  }

  GameRecord? _parse(Map<String, dynamic> record) {
    try {
      return GameListing.fromRecord(record);
    } on FormatException {
      return null;
    }
  }

  static Map<String, dynamic> _decodeRecord(String? stored) {
    if (stored == null) return const {};
    try {
      final decoded = jsonDecode(stored);
      return decoded is Map<String, dynamic> ? decoded : const {};
    } on FormatException {
      return const {};
    }
  }

  /// Whether two build references name the same build. Two listings without
  /// a build reference are "the same": no release.
  static bool _sameBuild(
    ({String uri, String cid})? a,
    ({String uri, String cid})? b,
  ) => a?.uri == b?.uri && a?.cid == b?.cid;

  String? _nameOf(String uri) {
    final rows = db.select('SELECT record FROM hub_games WHERE uri=?', [uri]);
    if (rows.isEmpty || rows.first['record'] == null) return null;
    try {
      return (jsonDecode(rows.first['record'] as String) as Map)['name']
          as String?;
    } on FormatException {
      return null;
    }
  }

  // ---- Reads ---------------------------------------------------------------

  static const maxLimit = 50;

  /// Listed games (not gone and not soft-hidden), highest boost first then
  /// newest publication; [tag] narrows to a tag.
  ({List<DirectoryGame> games, String? cursor}) games({
    String? tag,
    int limit = 30,
    String? cursor,
  }) {
    final size = limit.clamp(1, maxLimit);
    int? cursorBoost;
    int? cursorSeq;
    if (cursor != null && cursor.isNotEmpty) {
      final colon = cursor.indexOf(':');
      if (colon > 0) {
        cursorBoost = int.tryParse(cursor.substring(0, colon));
        cursorSeq = int.tryParse(cursor.substring(colon + 1));
      } else {
        cursorSeq = int.tryParse(cursor);
      }
    }
    final cursorWhere = cursorBoost != null && cursorSeq != null
        ? 'AND (g.feed_boost, g.seq) < (?, ?)'
        : cursorSeq != null
        ? 'AND (g.feed_boost, g.seq) < (0, ?)'
        : '';
    final rows = db.select(
      '''
      SELECT g.*, g.feed_boost AS curation_boost
      FROM hub_games g
      ${tag == null ? '' : 'JOIN hub_game_tags t ON t.did=g.did AND t.rkey=g.rkey AND t.tag=?'}
      WHERE g.gone=0 AND g.feed_hidden=0 $cursorWhere
      ORDER BY g.feed_boost DESC, g.seq DESC LIMIT ?
    ''',
      [
        ?tag,
        if (cursorBoost != null && cursorSeq != null) ...[
          cursorBoost,
          cursorSeq,
        ] else
          ?cursorSeq,
        size + 1,
      ],
    );
    String? nextCursor;
    if (rows.length > size) {
      final last = rows[size - 1];
      final b = (last['curation_boost'] as int?) ?? 0;
      final s = last['seq'] as int;
      nextCursor = b == 0 ? '$s' : '$b:$s';
    }
    return (
      games: [for (final row in rows.take(size)) _game(row)],
      cursor: nextCursor,
    );
  }

  /// All public, non-hidden, non-blocked games for XML sitemap generation,
  /// newest first, up to [limit] (Sitemaps 0.9 max is 50,000 URLs).
  List<
    ({
      String did,
      String rkey,
      String slug,
      bool slugUnique,
      DateTime updatedAt,
    })
  >
  sitemapGames({int limit = 50000}) {
    final cap = limit.clamp(1, 50000);
    final rows = db.select(
      '''
      SELECT g.did, g.rkey, g.uri, g.slug, g.updated_at, g.indexed_at
      FROM hub_games g
      LEFT JOIN feed_curation c ON c.game_uri = g.uri
      WHERE g.gone=0 AND COALESCE(c.hidden, 0)=0
      ORDER BY g.seq DESC
      LIMIT ?
      ''',
      [cap],
    );
    final visible = <({
      String did,
      String rkey,
      String slug,
      DateTime updatedAt,
    })>[];
    final slugCounts = <(String, String), int>{};
    for (final row in rows) {
      final did = row['did'] as String;
      final uri = row['uri'] as String;
      if (_didBlocked(did) || _gameBlocked(uri)) continue;
      final rkey = row['rkey'] as String;
      final rawSlug = (row['slug'] as String? ?? '').trim();
      final slug = rawSlug.isEmpty ? rkey : rawSlug;
      final ts = DateTime.tryParse(
            (row['updated_at'] as String?) ??
                (row['indexed_at'] as String? ?? ''),
          ) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
      visible.add((did: did, rkey: rkey, slug: slug, updatedAt: ts.toUtc()));
      slugCounts[(did, slug)] = (slugCounts[(did, slug)] ?? 0) + 1;
    }
    return [
      for (final item in visible)
        (
          did: item.did,
          rkey: item.rkey,
          slug: item.slug,
          slugUnique: (slugCounts[(item.did, item.slug)] ?? 1) == 1,
          updatedAt: item.updatedAt,
        ),
    ];
  }

  /// One game; null when unknown or gone (the tombstone is not handed out).
  DirectoryGame? game(String did, String rkey) {
    if (!isGameKey(rkey)) return null;
    final rows = db.select(
      'SELECT * FROM hub_games WHERE did=? AND rkey=? AND gone=0',
      [did, rkey],
    );
    return rows.isEmpty ? null : _game(rows.first);
  }

  /// Resolve the friendly route, including duplicate slugs and raw record keys.
  ({DirectoryGame game, bool unique, String slug})? resolveGame(
    String did,
    String segment,
  ) {
    if (_didBlocked(did)) return null;
    final suffix = segment.split('--').last;
    final key = isGameKey(suffix) ? suffix : null;
    final keyed = key == null ? null : game(did, key);
    final slug = keyed == null ? segment : _gameSlug(keyed.name, keyed.rkey);
    final rows = db
        .select(
          'SELECT * FROM hub_games WHERE did=? AND slug=? AND gone=0 ORDER BY updated_at DESC, seq DESC',
          [did, slug],
        )
        .where((row) => !_gameBlocked(row['uri'] as String))
        .take(2)
        .toList();
    if (rows.isEmpty || (keyed != null && _gameBlocked(keyed.uri))) return null;
    return (
      game: keyed ?? _game(rows.first),
      unique: rows.length == 1,
      slug: slug,
    );
  }

  /// Whether a tombstone exists for a game that was once listed.
  bool tombstoned(String did, String rkey) => db.select(
    'SELECT 1 FROM hub_games WHERE did=? AND rkey=? AND gone=1',
    [did, rkey],
  ).isNotEmpty;

  /// The activity feed, newest first. Cursor = the last row's `seq`.
  ({List<Map<String, dynamic>> items, String? cursor}) activity({
    int limit = 30,
    String? cursor,
  }) {
    final size = limit.clamp(1, maxLimit);
    final after = int.tryParse(cursor ?? '');
    final rows = db.select(
      '''
      SELECT * FROM hub_activity ${after == null ? '' : 'WHERE seq<?'}
      ORDER BY seq DESC LIMIT ?
    ''',
      [?after, size + 1],
    );
    return (
      items: [for (final row in rows.take(size)) _activityJson(row)],
      cursor: rows.length > size ? '${rows[size - 1]['seq']}' : null,
    );
  }

  /// Counts for the panel and the gauntlet.
  ({int listed, int gone, int activity}) counts() {
    final row = db.select('''
      SELECT
        (SELECT COUNT(*) FROM hub_games WHERE gone=0) AS listed,
        (SELECT COUNT(*) FROM hub_games WHERE gone=1) AS gone,
        (SELECT COUNT(*) FROM hub_activity) AS activity
    ''').first;
    return (
      listed: row['listed'] as int,
      gone: row['gone'] as int,
      activity: row['activity'] as int,
    );
  }

  DirectoryGame _game(Row row) => DirectoryGame(
    did: row['did'] as String,
    rkey: row['rkey'] as String,
    uri: row['uri'] as String,
    cid: row['cid'] as String,
    record: jsonDecode(row['record'] as String) as Map<String, dynamic>,
    iconCid: row['icon_cid'] as String?,
    source: row['source'] as String,
    indexedAt: DateTime.parse(row['indexed_at'] as String),
    boost: row.keys.contains('curation_boost')
        ? (row['curation_boost'] as int?) ?? 0
        : 0,
  );

  void _session(FirehoseCommit commit, FirehoseOp op) {
    // A malformed or restricted update must not leave a stale public listing.
    void remove() {
      db.execute('DELETE FROM hub_sessions WHERE did=? AND rkey=?', [
        commit.repo,
        op.rkey,
      ]);
    }

    final record = op.record;
    if (op.action == 'delete' || record == null || op.cid == null) {
      return remove();
    }
    final WorldRecordData world;
    try {
      world = WorldRecordData.fromJson(record);
    } on FormatException {
      return remove();
    }
    final gameUri = world.gameUri;
    if (_didBlocked(commit.repo) || _gameBlocked(gameUri)) {
      return remove();
    }
    final safeEndpoint = _safeEndpointUrl(
      world.endpoint,
      allowPrivateNetwork: allowPrivateNetwork,
    );
    if (world.endpoint != null && safeEndpoint == null) return remove();
    final rawWorld = record['world'];
    if (rawWorld != null && (rawWorld is! String || rawWorld.length > 256)) {
      return remove();
    }
    final rawTemplate = record['template'];
    if (rawTemplate != null &&
        (rawTemplate is! String || rawTemplate.length > 32)) {
      return remove();
    }
    // Only index sessions for real, currently listed games.
    final knownGame = db.select(
      'SELECT 1 FROM hub_games WHERE uri=? AND gone=0 LIMIT 1',
      [gameUri],
    );
    if (knownGame.isEmpty) return remove();

    final nowDt = _now().toUtc();
    final parsedExpires = world.expiresAt;
    String? expiresAt;
    if (parsedExpires != null) {
      if (!parsedExpires.isAfter(nowDt)) return remove();
      expiresAt = parsedExpires.toIso8601String();
    }
    final uri = WorldId(commit.repo, op.rkey).atUri;
    final now = nowDt.toIso8601String();
    String? configJson;
    if (world.config != null) {
      final encoded = jsonEncode(world.config);
      if (encoded.length <= 65536) {
        configJson = encoded;
      }
    }
    db.execute(
      '''
      INSERT INTO hub_sessions (
        did, rkey, uri, cid, game_uri, world_uri, endpoint, template,
        capacity, listed, hosting, status, label, config_json, created_at, expires_at, indexed_at
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(did, rkey) DO UPDATE SET
        cid=excluded.cid, game_uri=excluded.game_uri, world_uri=excluded.world_uri,
        endpoint=excluded.endpoint, template=excluded.template,
        capacity=excluded.capacity, listed=excluded.listed,
        hosting=excluded.hosting, status=excluded.status, label=excluded.label,
        config_json=excluded.config_json, expires_at=excluded.expires_at, indexed_at=excluded.indexed_at
      ''',
      [
        commit.repo,
        op.rkey,
        uri,
        op.cid,
        gameUri,
        rawWorld,
        safeEndpoint,
        rawTemplate,
        world.capacity,
        world.listed ? 1 : 0,
        world.hosting?.wireValue,
        world.status.wireValue,
        world.label,
        configJson,
        world.createdAt.toIso8601String(),
        expiresAt,
        now,
      ],
    );
    // Enforce per-DID active session cap (evict oldest beyond limit).
    db.execute(
      'DELETE FROM hub_sessions WHERE did=? AND expires_at IS NOT NULL AND expires_at <= ?',
      [commit.repo, now],
    );
    db.execute(
      '''
      DELETE FROM hub_sessions
      WHERE did = ?
        AND rkey NOT IN (
          SELECT rkey FROM hub_sessions
          WHERE did = ?
          ORDER BY created_at DESC, rkey DESC
          LIMIT ?
        )
      ''',
      [commit.repo, commit.repo, maxWorldsPerDid],
    );
  }

  /// Active (unexpired) listed worlds indexed from `gg.devolve.world` records.
  List<Map<String, dynamic>> sessions({
    String? game,
    String? hostDid,
    WorldStatus? status = WorldStatus.active,
    int limit = 50,
  }) {
    final now = _now().toUtc().toIso8601String();
    // Prune expired rows opportunistically.
    db.execute(
      'DELETE FROM hub_sessions WHERE expires_at IS NOT NULL AND expires_at <= ?',
      [now],
    );
    final where = <String>[
      '(expires_at IS NULL OR expires_at > ?)',
      'listed = 1',
    ];
    final args = <Object?>[now];
    if (hostDid != null && hostDid.isNotEmpty) {
      where.add('did = ?');
      args.add(hostDid);
    }
    if (status != null) {
      where.add('status = ?');
      args.add(status.wireValue);
    }
    if (game != null && game.isNotEmpty) {
      where.add('game_uri = ?');
      args.add(game);
    }
    args.add(limit.clamp(1, 100));
    final rows = db.select(
      'SELECT * FROM hub_sessions WHERE ${where.join(' AND ')} '
      'ORDER BY created_at DESC LIMIT ?',
      args,
    );
    return [
      for (final row in rows)
        {
          'did': row['did'],
          'rkey': row['rkey'],
          'uri': row['uri'],
          'cid': row['cid'],
          'game': row['game_uri'],
          if (row['world_uri'] != null) 'world': row['world_uri'],
          if (row['endpoint'] != null) 'endpoint': row['endpoint'],
          if (row['template'] != null) 'template': row['template'],
          'capacity': row['capacity'],
          'listed': (row['listed'] as int) != 0,
          if (row['hosting'] != null) 'hosting': row['hosting'],
          'status': row['status'],
          if (row['label'] != null) 'label': row['label'],
          if (row['config_json'] != null)
            'config': jsonDecode(row['config_json'] as String),
          'createdAt': row['created_at'],
          if (row['expires_at'] != null) 'expiresAt': row['expires_at'],
        },
    ];
  }

  Map<String, dynamic> _activityJson(Row row) => {
    'at': row['at'],
    'kind': row['kind'],
    'title': row['title'],
    'detail': row['detail'],
    'players': jsonDecode(row['players'] as String),
    'uri': row['uri'],
    'gameUri': row['game_uri'],
    'gameName': row['game_name'],
    'spectateUrl': row['spectate_url'],
  };

  // ---- Announcement queue --------------------------------------------------

  /// Marks any already-indexed games that predate enabling the announcer so
  /// turning the announcer on never retroactively announces existing games.
  void markPreexistingAnnouncements() {
    final now = _now().toUtc().toIso8601String();
    db.execute(
      '''
      INSERT OR IGNORE INTO hub_announcements
        (uri, did, rkey, first_seen, announced_at, next_attempt)
      SELECT uri, did, rkey, indexed_at, 'preexisting', ?
      FROM hub_games
      ''',
      [now],
    );
  }

  /// Newly published games that have survived [readyBefore] without being
  /// unpublished, hidden, or blocked, and have not yet been announced.
  List<DirectoryGame> pendingAnnouncements({
    required DateTime readyBefore,
    required DateTime now,
    int limit = 10,
    int maxAttempts = 5,
  }) {
    final rows = db.select(
      '''
      SELECT g.did, g.rkey, g.uri, g.cid, g.record, g.icon_cid, g.source, g.indexed_at
      FROM hub_announcements a
      JOIN hub_games g ON g.uri = a.uri
      LEFT JOIN feed_curation c ON c.game_uri = g.uri
      WHERE a.announced_at IS NULL
        AND a.attempts < ?
        AND a.first_seen <= ?
        AND a.next_attempt <= ?
        AND g.gone = 0
        AND g.cid IS NOT NULL
        AND g.record IS NOT NULL
        AND COALESCE(c.hidden, 0) = 0
      ORDER BY a.first_seen ASC
      LIMIT ?
      ''',
      [
        maxAttempts,
        readyBefore.toUtc().toIso8601String(),
        now.toUtc().toIso8601String(),
        limit.clamp(1, 50),
      ],
    );
    final out = <DirectoryGame>[];
    for (final row in rows) {
      final did = row['did'] as String;
      final uri = row['uri'] as String;
      if (_didBlocked(did) || _gameBlocked(uri)) {
        continue;
      }
      out.add(
        DirectoryGame(
          did: did,
          rkey: row['rkey'] as String,
          uri: uri,
          cid: row['cid'] as String,
          record: jsonDecode(row['record'] as String) as Map<String, dynamic>,
          iconCid: row['icon_cid'] as String?,
          source: row['source'] as String,
          indexedAt: DateTime.parse(row['indexed_at'] as String),
        ),
      );
    }
    return out;
  }

  /// Active games by [did] whose normalized slug equals [slug].
  int countGamesWithSlug(
    String did,
    String slug,
    String Function(String) slugify,
  ) {
    final rows = db.select(
      'SELECT record, rkey FROM hub_games WHERE did=? AND gone=0 AND record IS NOT NULL',
      [did],
    );
    var count = 0;
    for (final row in rows) {
      try {
        final rec = jsonDecode(row['record'] as String) as Map;
        final name = (rec['name'] as String? ?? '').trim();
        final s = slugify(name);
        final effective = s.isNotEmpty ? s : row['rkey'] as String;
        if (effective == slug) count++;
      } on FormatException {
        // Ignore malformed mirror row
      }
    }
    return count;
  }

  void markAnnounced(String uri, {required String postUri}) {
    final now = _now().toUtc().toIso8601String();
    db.execute(
      '''
      UPDATE hub_announcements
      SET announced_at=?, post_uri=?, last_error=NULL
      WHERE uri=?
      ''',
      [now, postUri, uri],
    );
  }

  void recordAnnouncementFailure(
    String uri, {
    required String error,
    required DateTime nextAttempt,
  }) {
    db.execute(
      '''
      UPDATE hub_announcements
      SET attempts = attempts + 1,
          next_attempt = ?,
          last_error = ?
      WHERE uri = ?
      ''',
      [
        nextAttempt.toUtc().toIso8601String(),
        error.length > 500 ? error.substring(0, 500) : error,
        uri,
      ],
    );
  }
}
