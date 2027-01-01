import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import '../../sqlite_database.dart';
import 'analytics.dart';

/// What a first-seen key names: a catalog URI or a publisher DID.
enum FirstSeenKind { game, publisher }

/// The analytics database: a separate SQLite file from the directory.
///
/// Keeping it apart means different retention (daily rows for 13 months,
/// World snapshots for 48 hours, raw play events for 24 hours), a bloated
/// or corrupted analytics file never affects the directory index, and
/// backup policy can exclude it.
///
/// Writers: [CatalogRollup] from one timer, and the play-event ingest
/// path when a batch arrives. Both run on the same isolate as the
/// connection, so calls interleave rather than race; each write is a
/// single statement or a `BEGIN`/`COMMIT` pair. Reads (the operator API)
/// use the same connection.
final class AnalyticsStore {
  AnalyticsStore._(this._db, DateTime Function() now) : _now = now;

  /// Opens or creates the analytics database at [path].
  factory AnalyticsStore.open(String path, {DateTime Function()? now}) =>
      AnalyticsStore._(openSqliteDatabase(path), now ?? DateTime.now)
        .._initialize();

  /// An in-memory analytics database, for tests.
  factory AnalyticsStore.inMemory({DateTime Function()? now}) =>
      AnalyticsStore._(sqlite3.openInMemory(), now ?? DateTime.now)
        .._initialize();

  final Database _db;
  final DateTime Function() _now;
  bool _closed = false;

  static const dailyRetention = Duration(days: 396); // 13 months
  static const worldSnapshotRetention = Duration(hours: 48);

  /// Raw play events are kept only long enough to repair a day that is
  /// still open. The per-day summary outlives them.
  static const playEventRetention = Duration(hours: 24);

  /// After this long without `play` or `failed`, a launch is unresolved:
  /// it is no longer expected to produce a terminal event, and is counted
  /// as such rather than left open forever.
  static const playUnresolvedAfter = Duration(seconds: 60);

  void _initialize() {
    _db.execute('PRAGMA busy_timeout = 5000;');
    _db.execute('PRAGMA journal_mode = WAL;');
    _db.execute('PRAGMA synchronous = NORMAL;');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_meta (
        key   TEXT PRIMARY KEY,
        value TEXT NOT NULL
      )
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_first_seen (
        key        TEXT PRIMARY KEY,
        kind       TEXT NOT NULL CHECK (kind IN ('game', 'publisher')),
        first_seen TEXT NOT NULL,
        baseline   INTEGER NOT NULL DEFAULT 0
      )
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_catalog_daily (
        day      TEXT NOT NULL,
        metric   TEXT NOT NULL,
        value    INTEGER,
        coverage TEXT NOT NULL,
        PRIMARY KEY (day, metric)
      )
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_world_snapshot (
        at       TEXT NOT NULL PRIMARY KEY,
        worlds   INTEGER NOT NULL,
        capacity INTEGER NOT NULL
      )
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_level (
        at         TEXT NOT NULL PRIMARY KEY,
        published  INTEGER NOT NULL,
        listed     INTEGER NOT NULL,
        publishers INTEGER NOT NULL
      )
    ''');
    // One row per distinct (launch, kind): the deduplication key. Receipt
    // time dates the event; the shell has no trustworthy clock.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_play_event (
        launch     TEXT NOT NULL,
        kind       TEXT NOT NULL CHECK (kind IN ('launch', 'loaded', 'play', 'failed')),
        game       TEXT NOT NULL,
        cid        TEXT NOT NULL,
        received   TEXT NOT NULL,
        day        TEXT NOT NULL,
        entry_ms   INTEGER,
        load_ms    INTEGER,
        failure    TEXT CHECK (failure IS NULL OR failure IN ('entry_status', 'entry_fetch', 'shell_setup')),
        PRIMARY KEY (launch, kind)
      )
    ''');
    _db.execute(
      'CREATE INDEX IF NOT EXISTS analytics_play_event_day '
      'ON analytics_play_event (day, game)',
    );
    // Per-day, per-game summary. The counts are recomputed from events on
    // each rollup tick while the day is open, so they cannot drift from
    // the events they describe; the histogram is stored as fixed-bucket
    // counts so percentiles survive the raw events being pruned.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_play_daily (
        day        TEXT NOT NULL,
        game       TEXT NOT NULL,
        launches   INTEGER NOT NULL,
        loaded     INTEGER NOT NULL,
        plays      INTEGER NOT NULL,
        failed     INTEGER NOT NULL,
        unresolved INTEGER NOT NULL,
        hist       TEXT NOT NULL,
        coverage   TEXT NOT NULL,
        PRIMARY KEY (day, game)
      )
    ''');

    // ---- runtime analytics ------------------------------------------------
    // Installation-wide daily rows, written by RuntimeRollup.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_daily (
        day      TEXT NOT NULL,
        metric   TEXT NOT NULL,
        value    INTEGER,
        coverage TEXT NOT NULL,
        PRIMARY KEY (day, metric)
      )
    ''');
    // The daily pseudonym secret, base64 of 32 bytes, one per UTC day. The
    // same secret is issued to every enrolled runtime, so keys derived under
    // it are comparable across runtimes. Discarded after the correction
    // window (see RuntimeRollup.prune).
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_key (
        day    TEXT PRIMARY KEY,
        secret TEXT NOT NULL
      )
    ''');
    // One current boot per enrolled runtime (source = worker node ID).
    // `received` is the AppView's clock at the last live sample: a source
    // with no report for 45 s is stale and leaves the live counts.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_boot (
        source   TEXT PRIMARY KEY,
        boot     TEXT NOT NULL,
        seq      INTEGER NOT NULL,
        at       TEXT NOT NULL,
        received TEXT NOT NULL,
        missed   INTEGER NOT NULL DEFAULT 0
      )
    ''');
    final bootColumns = _db.select(
      'PRAGMA table_info(analytics_runtime_boot)',
    );
    if (!bootColumns.any((column) => column['name'] == 'missed')) {
      _db.execute(
        'ALTER TABLE analytics_runtime_boot '
        'ADD COLUMN missed INTEGER NOT NULL DEFAULT 0',
      );
    }
    // Deduplication key for a sample: (source, boot, seq). `received` lets
    // old receipts be pruned even while the boot is still the current one.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_receipt (
        source   TEXT NOT NULL,
        boot     TEXT NOT NULL,
        seq      INTEGER NOT NULL,
        received TEXT NOT NULL,
        PRIMARY KEY (source, boot, seq)
      )
    ''');
    // The latest live sample of the current boot, per World.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_live_world (
        source    TEXT NOT NULL,
        world     TEXT NOT NULL,
        game      TEXT,
        connected INTEGER NOT NULL,
        reserved  INTEGER NOT NULL,
        capacity  INTEGER NOT NULL,
        PRIMARY KEY (source, world)
      )
    ''');
    final liveWorldColumns = _db.select(
      'PRAGMA table_info(analytics_runtime_live_world)',
    );
    if (!liveWorldColumns.any((column) => column['name'] == 'game')) {
      _db.execute(
        'ALTER TABLE analytics_runtime_live_world ADD COLUMN game TEXT',
      );
    }
    // The account keys connected in the latest live sample of the current
    // boot, per source. Distinct across fresh sources gives connected
    // accounts now.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_live_account (
        source  TEXT NOT NULL,
        account TEXT NOT NULL,
        PRIMARY KEY (source, account)
      )
    ''');
    // The same, attributed to a game: an account connected in a game's World
    // right now. An account in two games appears twice, and counts once for
    // each — the definition the design names. Distinct across fresh sources
    // gives the per-game connected accounts now.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_live_account_game (
        source  TEXT NOT NULL,
        game    TEXT NOT NULL,
        account TEXT NOT NULL,
        PRIMARY KEY (source, game, account)
      )
    ''');
    // Distinct account/world keys observed during a day, from each sample's
    // connected sets and its since-last-seen deltas. A visit that started
    // and ended between two samples still leaves a `seen`/`used` entry.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_seen (
        day  TEXT NOT NULL,
        kind TEXT NOT NULL CHECK (kind IN ('account', 'world')),
        key  TEXT NOT NULL,
        PRIMARY KEY (day, kind, key)
      )
    ''');
    // Per aligned sample boundary, per source: the connected and reserved
    // counts reported at that boundary. Peak slots is the highest sum across
    // sources at one boundary, never a sum of per-source peaks.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_boundary (
        at        TEXT NOT NULL,
        source    TEXT NOT NULL,
        connected INTEGER NOT NULL,
        reserved  INTEGER NOT NULL,
        PRIMARY KEY (at, source)
      )
    ''');
    // Per-minute installation-wide live levels, so a closed day's final
    // value is looked up rather than assumed (the runtime counterpart of
    // analytics_level).
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_level (
        at         TEXT NOT NULL PRIMARY KEY,
        accounts   INTEGER NOT NULL,
        worlds     INTEGER NOT NULL,
        slots      INTEGER NOT NULL
      )
    ''');

    // ---- per-game runtime attribution ------------------------------------
    // The installation-wide tables above are the operator's view. A
    // publisher sees only their own game, so the world-level metrics are
    // also attributed per game from the `game` the runtime reported on each
    // World. These tables mirror the installation-wide ones and are kept
    // separate so the existing rows — and the two account metrics, which are
    // not attributed per game at all — are unaffected.

    // Worlds used during a day, per game: distinct World keys.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_game_seen (
        day  TEXT NOT NULL,
        game TEXT NOT NULL,
        kind TEXT NOT NULL DEFAULT 'world',
        key  TEXT NOT NULL,
        PRIMARY KEY (day, game, kind, key)
      )
    ''');
    // Added with per-game account attribution: the table started world-only.
    final gameSeenColumns = _db.select(
      'PRAGMA table_info(analytics_runtime_game_seen)',
    );
    if (!gameSeenColumns.any((column) => column['name'] == 'kind')) {
      // The old table was keyed (day, game, key), which is still unique
      // under the new key with kind fixed at 'world'; rebuild so the
      // primary key includes the kind.
      _db.execute(
        'ALTER TABLE analytics_runtime_game_seen RENAME TO '
        'analytics_runtime_game_seen_old',
      );
      _db.execute('''
        CREATE TABLE analytics_runtime_game_seen (
          day  TEXT NOT NULL,
          game TEXT NOT NULL,
          kind TEXT NOT NULL DEFAULT 'world',
          key  TEXT NOT NULL,
          PRIMARY KEY (day, game, kind, key)
        )
      ''');
      _db.execute(
        'INSERT INTO analytics_runtime_game_seen (day, game, kind, key) '
        "SELECT day, game, 'world', key FROM analytics_runtime_game_seen_old",
      );
      _db.execute('DROP TABLE analytics_runtime_game_seen_old');
    }
    // Per aligned boundary, per source, per game: connected slots. A source
    // hosts several games, so a peak per game is the highest sum across the
    // sources that reported that game at the same boundary.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_game_boundary (
        at        TEXT NOT NULL,
        source    TEXT NOT NULL,
        game      TEXT NOT NULL,
        connected INTEGER NOT NULL,
        PRIMARY KEY (at, source, game)
      )
    ''');
    // Per-minute per-game live levels, so a closed day's final value per
    // game is looked up rather than assumed.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_game_level (
        at       TEXT NOT NULL,
        game     TEXT NOT NULL,
        worlds   INTEGER NOT NULL,
        slots    INTEGER NOT NULL,
        accounts INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (at, game)
      )
    ''');
    final gameLevelColumns = _db.select(
      'PRAGMA table_info(analytics_runtime_game_level)',
    );
    if (!gameLevelColumns.any((column) => column['name'] == 'accounts')) {
      _db.execute(
        'ALTER TABLE analytics_runtime_game_level '
        'ADD COLUMN accounts INTEGER NOT NULL DEFAULT 0',
      );
    }
    // Per-game daily rows, written by RuntimeRollup.
    _db.execute('''
      CREATE TABLE IF NOT EXISTS analytics_runtime_game_daily (
        day      TEXT NOT NULL,
        game     TEXT NOT NULL,
        metric   TEXT NOT NULL,
        value    INTEGER,
        coverage TEXT NOT NULL,
        PRIMARY KEY (day, game, metric)
      )
    ''');
  }

  // ---- meta ---------------------------------------------------------------

  String? meta(String key) {
    final rows = _db.select('SELECT value FROM analytics_meta WHERE key=?', [
      key,
    ]);
    return rows.isEmpty ? null : rows.first['value'] as String?;
  }

  void setMeta(String key, String value) {
    _db.execute(
      'INSERT INTO analytics_meta (key, value) VALUES (?, ?) '
      'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
      [key, value],
    );
  }

  /// The last outbox sequence applied to this store; null before the first.
  int? get cursor => int.tryParse(meta('cursor_seq') ?? '');

  /// Advances the cursor from [expected] to [next]. False when another
  /// writer moved it first, which keeps a replayed drain from applying
  /// the same rows twice.
  bool advanceCursor(int? expected, int next) {
    if (expected == null) {
      _db.execute(
        "INSERT OR IGNORE INTO analytics_meta (key, value) VALUES ('cursor_seq', ?)",
        [next.toString()],
      );
      return cursor == next;
    }
    _db.execute(
      "UPDATE analytics_meta SET value=? WHERE key='cursor_seq' AND value=?",
      [next.toString(), expected.toString()],
    );
    return _db.updatedRows == 1;
  }

  // ---- first seen ---------------------------------------------------------

  /// Records that [key] was first observed at [at]. Returns true when the
  /// row is new, false when it was already known (a returning game or
  /// publisher, which is not a new one).
  bool noteFirstSeen({
    required String key,
    required FirstSeenKind kind,
    required DateTime at,
    bool baseline = false,
  }) {
    _db.execute(
      'INSERT OR IGNORE INTO analytics_first_seen (key, kind, first_seen, baseline) '
      'VALUES (?, ?, ?, ?)',
      [key, kind.name, at.toUtc().toIso8601String(), baseline ? 1 : 0],
    );
    return _db.updatedRows == 1;
  }

  /// Keys first seen (after the baseline) on [day].
  int firstSeenCount(FirstSeenKind kind, AnalyticsDay day) {
    final row = _db.select(
      'SELECT COUNT(*) AS n FROM analytics_first_seen '
      'WHERE kind=? AND baseline=0 AND substr(first_seen, 1, 10)=?',
      [kind.name, day],
    ).first;
    return row['n'] as int;
  }

  // ---- daily --------------------------------------------------------------

  /// The stored row for [day] and [metric], if any (catalog metrics only;
  /// runtime metrics use [runtimeDaily] and the live level).
  ({int? value, AnalyticsCoverage coverage})? daily(
    AnalyticsDay day,
    AnalyticsMetric metric,
  ) {
    final rows = _db.select(
      'SELECT value, coverage FROM analytics_catalog_daily WHERE day=? AND metric=?',
      [day, metric.wireValue],
    );
    if (rows.isEmpty) return null;
    final coverage = AnalyticsCoverage.values.firstWhere(
      (c) => c.wireValue == rows.first['coverage'],
    );
    return (value: rows.first['value'] as int?, coverage: coverage);
  }

  /// Writes [value] for [day]/[metric] while the day is open. An existing
  /// `partial` coverage is kept over `complete`, so a day that was ever
  /// flagged stays flagged until it is finalized.
  void writeDaily(
    AnalyticsDay day,
    AnalyticsMetric metric,
    int? value,
    AnalyticsCoverage coverage,
  ) {
    _db.execute(
      'INSERT INTO analytics_catalog_daily (day, metric, value, coverage) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(day, metric) DO UPDATE SET '
      'value=excluded.value, '
      'coverage=CASE WHEN analytics_catalog_daily.coverage = ? '
      'THEN analytics_catalog_daily.coverage ELSE excluded.coverage END',
      [
        day,
        metric.wireValue,
        value,
        coverage.wireValue,
        AnalyticsCoverage.partial.wireValue,
      ],
    );
  }

  /// Writes the final row for a closed day. Coverage is whatever the
  /// rollup decided, not a merge with the interim value; after this the
  /// row is not expected to change.
  void finalizeDaily(
    AnalyticsDay day,
    AnalyticsMetric metric,
    int? value,
    AnalyticsCoverage coverage,
  ) {
    _db.execute(
      'INSERT INTO analytics_catalog_daily (day, metric, value, coverage) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(day, metric) DO UPDATE SET '
      'value=excluded.value, coverage=excluded.coverage',
      [day, metric.wireValue, value, coverage.wireValue],
    );
  }

  /// Every metric stored for [day].
  Map<AnalyticsMetric, ({int? value, AnalyticsCoverage coverage})> dailyRow(
    AnalyticsDay day,
  ) {
    final out = <AnalyticsMetric, ({int? value, AnalyticsCoverage coverage})>{};
    for (final row in _db.select(
      'SELECT metric, value, coverage FROM analytics_catalog_daily WHERE day=?',
      [day],
    )) {
      final metric = AnalyticsMetric.tryParse(row['metric'] as String);
      if (metric == null) continue;
      final coverage = AnalyticsCoverage.values.firstWhere(
        (c) => c.wireValue == row['coverage'],
        orElse: () => AnalyticsCoverage.unavailable,
      );
      out[metric] = (value: row['value'] as int?, coverage: coverage);
    }
    return out;
  }

  /// Deletes daily rows older than [dailyRetention].
  void pruneDaily() {
    final cutoff = analyticsDay(_now().toUtc().subtract(dailyRetention));
    _db.execute('DELETE FROM analytics_catalog_daily WHERE day < ?', [cutoff]);
  }

  // ---- world snapshots ----------------------------------------------------

  void writeWorldSnapshot(
    DateTime at, {
    required int worlds,
    required int capacity,
  }) {
    // One row per minute: repeated ticks within a minute update in place.
    final key = _minuteKey(at);
    _db.execute(
      'INSERT INTO analytics_world_snapshot (at, worlds, capacity) VALUES (?, ?, ?) '
      'ON CONFLICT(at) DO UPDATE SET worlds=excluded.worlds, capacity=excluded.capacity',
      [key, worlds, capacity],
    );
  }

  /// The most recent World snapshot, if any.
  ({DateTime at, int worlds, int capacity})? latestWorldSnapshot() {
    final rows = _db.select(
      'SELECT at, worlds, capacity FROM analytics_world_snapshot ORDER BY at DESC LIMIT 1',
    );
    if (rows.isEmpty) return null;
    final at = DateTime.tryParse(rows.first['at'] as String);
    if (at == null) return null;
    return (
      at: at,
      worlds: rows.first['worlds'] as int,
      capacity: rows.first['capacity'] as int,
    );
  }

  /// The last World snapshot taken before the end of [day]: the value the
  /// day closed at. Null when no snapshot predates that boundary, so a
  /// value is never carried over from before measurement began.
  ({int worlds, int capacity})? worldSnapshotAtEndOf(AnalyticsDay day) {
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    final rows = _db.select(
      'SELECT worlds, capacity FROM analytics_world_snapshot WHERE at < ? ORDER BY at DESC LIMIT 1',
      [end],
    );
    if (rows.isEmpty) return null;
    return (
      worlds: rows.first['worlds'] as int,
      capacity: rows.first['capacity'] as int,
    );
  }

  /// Deletes World snapshots older than [worldSnapshotRetention].
  void pruneWorldSnapshots() {
    final cutoff = _minuteKey(_now().toUtc().subtract(worldSnapshotRetention));
    _db.execute('DELETE FROM analytics_world_snapshot WHERE at < ?', [cutoff]);
    _db.execute('DELETE FROM analytics_level WHERE at < ?', [cutoff]);
  }

  // ---- levels -------------------------------------------------------------

  void writeLevel(
    DateTime at, {
    required int published,
    required int listed,
    required int publishers,
  }) {
    final key = _minuteKey(at);
    _db.execute(
      'INSERT INTO analytics_level (at, published, listed, publishers) VALUES (?, ?, ?, ?) '
      'ON CONFLICT(at) DO UPDATE SET published=excluded.published, '
      'listed=excluded.listed, publishers=excluded.publishers',
      [key, published, listed, publishers],
    );
  }

  /// The most recent level, if any.
  ({int published, int listed, int publishers})? latestLevel() {
    final rows = _db.select(
      'SELECT published, listed, publishers FROM analytics_level ORDER BY at DESC LIMIT 1',
    );
    if (rows.isEmpty) return null;
    return (
      published: rows.first['published'] as int,
      listed: rows.first['listed'] as int,
      publishers: rows.first['publishers'] as int,
    );
  }

  /// The last level recorded strictly before the end of [day]. Null when
  /// nothing was recorded before that boundary.
  ({int published, int listed, int publishers})? levelAtEndOf(
    AnalyticsDay day,
  ) {
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    final rows = _db.select(
      'SELECT published, listed, publishers FROM analytics_level WHERE at < ? ORDER BY at DESC LIMIT 1',
      [end],
    );
    if (rows.isEmpty) return null;
    return (
      published: rows.first['published'] as int,
      listed: rows.first['listed'] as int,
      publishers: rows.first['publishers'] as int,
    );
  }

  static String _minuteKey(DateTime at) {
    final utc = at.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}'
        'T${two(utc.hour)}:${two(utc.minute)}Z';
  }

  // ---- play events --------------------------------------------------------

  /// Upper bounds of the load-time histogram buckets, in milliseconds, in
  /// ascending order. The last bucket is open-ended. Fixed so that a p95
  /// can be recomputed from stored counts after raw events are pruned.
  static const loadBucketsMs = <int>[
    250,
    500,
    1000,
    2000,
    4000,
    8000,
    16000,
    32000,
    60000,
  ];

  /// The bucket index for a load time: the first bound it does not exceed.
  static int loadBucket(int ms) {
    for (var i = 0; i < loadBucketsMs.length; i++) {
      if (ms <= loadBucketsMs[i]) return i;
    }
    return loadBucketsMs.length;
  }

  /// Stores a validated batch. Each event is inserted with
  /// `INSERT OR IGNORE`, so a retried batch (or a shell that reports the
  /// same stage twice) is stored once. Returns the number of events that
  /// were new.
  ///
  /// Every event is dated by its *launch's* receipt day, not its own: a
  /// `play` at 00:00:03 for a launch received at 23:59:50 belongs to the
  /// earlier day. When the launch event itself arrives after a later
  /// stage (a batch reordered in transit), the later stage's day wins and
  /// the launch is moved to it, so the launch stays whole.
  ///
  /// Runs in one transaction: a batch is applied whole or not at all.
  int storePlayBatch(PlayBatch batch) {
    final received = batch.receivedAt.toUtc();
    final receivedText = received.toIso8601String();
    final today = analyticsDay(received);
    _db.execute('BEGIN');
    try {
      var stored = 0;
      // Launch events first, so later stages find their launch's day.
      final ordered = [
        ...batch.events.where((e) => e.kind == PlayEventKind.launch),
        ...batch.events.where((e) => e.kind != PlayEventKind.launch),
      ];
      for (final e in ordered) {
        var day = today;
        if (e.kind != PlayEventKind.launch) {
          final existing = _db.select(
            'SELECT day FROM analytics_play_event WHERE launch=? AND kind=? '
            'LIMIT 1',
            [e.launch, PlayEventKind.launch.wireValue],
          );
          if (existing.isNotEmpty) day = existing.first['day'] as String;
        } else {
          // A launch arriving after its own later stages adopts their day.
          final later = _db.select(
            'SELECT day FROM analytics_play_event WHERE launch=? AND kind<>? '
            'LIMIT 1',
            [e.launch, PlayEventKind.launch.wireValue],
          );
          if (later.isNotEmpty) day = later.first['day'] as String;
          // And moves any earlier-stage rows that were stored on the wrong
          // day, so the launch is dated once and consistently.
          _db.execute('UPDATE analytics_play_event SET day=? WHERE launch=?', [
            day,
            e.launch,
          ]);
        }
        _db.execute(
          'INSERT OR IGNORE INTO analytics_play_event '
          '(launch, kind, game, cid, received, day, entry_ms, load_ms, failure) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [
            e.launch,
            e.kind.wireValue,
            e.game,
            e.cid,
            receivedText,
            day,
            e.entryMs,
            e.loadMs,
            e.failure?.wireValue,
          ],
        );
        stored += _db.updatedRows;
      }
      _db.execute('COMMIT');
      return stored;
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }

  /// Whether any play event has been stored for [launch].
  bool hasPlayLaunch(String launch) {
    final rows = _db.select(
      'SELECT 1 FROM analytics_play_event WHERE launch=? LIMIT 1',
      [launch],
    );
    return rows.isNotEmpty;
  }

  /// The earliest day that has stored play events; null when there are
  /// none. The rollup uses it to know where to start finalizing.
  String? earliestPlayEventDay() {
    final rows = _db.select('SELECT MIN(day) AS day FROM analytics_play_event');
    final day = rows.first['day'];
    return day is String ? day : null;
  }

  /// Raw events for [day], grouped by game. Used by the rollup to rebuild
  /// the day's summary; pruned after [playEventRetention].
  List<PlayEventRow> playEventsForDay(AnalyticsDay day) => [
    for (final row in _db.select(
      'SELECT launch, kind, game, cid, received, entry_ms, load_ms, failure '
      'FROM analytics_play_event WHERE day=?',
      [day],
    ))
      (
        launch: row['launch'] as String,
        kind: PlayEventKind.tryParse(row['kind'] as String)!,
        game: row['game'] as String,
        cid: row['cid'] as String,
        received: DateTime.parse(row['received'] as String),
        entryMs: row['entry_ms'] as int?,
        loadMs: row['load_ms'] as int?,
        failure: switch (row['failure']) {
          final String text => PlayFailure.tryParse(text),
          _ => null,
        },
      ),
  ];

  /// The stored summary for [day]/[game], if any.
  PlayDailyRow? playDaily(AnalyticsDay day, String game) {
    final rows = _db.select(
      'SELECT game, launches, loaded, plays, failed, unresolved, hist, coverage '
      'FROM analytics_play_daily WHERE day=? AND game=?',
      [day, game],
    );
    if (rows.isEmpty) return null;
    return _playDailyRow(rows.first);
  }

  /// Writes the summary for [day]. Overwrites: the summary is a derived
  /// value, recomputed from events each tick.
  void writePlayDaily(AnalyticsDay day, PlayDailyRow summary) {
    _db.execute(
      'INSERT INTO analytics_play_daily '
      '(day, game, launches, loaded, plays, failed, unresolved, hist, coverage) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(day, game) DO UPDATE SET '
      'launches=excluded.launches, loaded=excluded.loaded, '
      'plays=excluded.plays, failed=excluded.failed, '
      'unresolved=excluded.unresolved, hist=excluded.hist, '
      'coverage=excluded.coverage',
      [
        day,
        summary.game,
        summary.launches,
        summary.loaded,
        summary.plays,
        summary.failed,
        summary.unresolved,
        jsonEncode(summary.hist),
        summary.coverage.wireValue,
      ],
    );
  }

  /// Every per-game summary stored for [day].
  List<PlayDailyRow> playDailyForDay(AnalyticsDay day) => [
    for (final row in _db.select(
      'SELECT game, launches, loaded, plays, failed, unresolved, hist, coverage '
      'FROM analytics_play_daily WHERE day=?',
      [day],
    ))
      _playDailyRow(row),
  ];

  /// Deletes raw play events older than [playEventRetention]. Day
  /// summaries are kept; only the events they were computed from go.
  void prunePlayEvents() {
    final cutoff = _now()
        .toUtc()
        .subtract(playEventRetention)
        .toIso8601String();
    _db.execute('DELETE FROM analytics_play_event WHERE received < ?', [
      cutoff,
    ]);
    _db.execute('DELETE FROM analytics_play_daily WHERE day < ?', [
      analyticsDay(_now().toUtc().subtract(dailyRetention)),
    ]);
  }

  static PlayDailyRow _playDailyRow(Row row) => (
    game: row['game'] as String,
    launches: row['launches'] as int,
    loaded: row['loaded'] as int,
    plays: row['plays'] as int,
    failed: row['failed'] as int,
    unresolved: row['unresolved'] as int,
    hist: _decodeHist(row['hist'] as String),
    coverage: AnalyticsCoverage.values.firstWhere(
      (c) => c.wireValue == row['coverage'],
      orElse: () => AnalyticsCoverage.unavailable,
    ),
  );

  static List<int> _decodeHist(String text) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is List) {
        return [for (final n in decoded) n is int ? n : 0];
      }
    } on FormatException {
      // Falls through to an empty histogram.
    }
    return List.filled(loadBucketsMs.length + 1, 0);
  }

  // ---- runtime analytics --------------------------------------------------

  /// The daily pseudonym secret for [day] (base64 of 32 bytes), if issued.
  String? runtimeDayKey(String day) {
    final rows = _db.select(
      'SELECT secret FROM analytics_runtime_key WHERE day=?',
      [day],
    );
    return rows.isEmpty ? null : rows.first['secret'] as String;
  }

  /// Issues and stores a fresh day secret for [day] if none exists yet, and
  /// returns the stored one. The caller supplies 32 random bytes.
  String ensureRuntimeDayKey(String day, String Function() newSecretBase64) {
    _db.execute(
      'INSERT OR IGNORE INTO analytics_runtime_key (day, secret) VALUES (?, ?)',
      [day, newSecretBase64()],
    );
    return runtimeDayKey(day)!;
  }

  /// Day secrets that are still useful: [day] and the day before it (so a
  /// snapshot taken just after midnight can still carry yesterday's keys
  /// for the sample that closes yesterday).
  Map<String, String> runtimeDayKeys(String day) {
    final previous = analyticsDay(
      parseAnalyticsDay(day)!.subtract(const Duration(days: 1)),
    );
    final rows = _db.select(
      'SELECT day, secret FROM analytics_runtime_key WHERE day=? OR day=?',
      [previous, day],
    );
    return {
      for (final row in rows) row['day'] as String: row['secret'] as String,
    };
  }

  void pruneRuntimeDayKeys(String day) {
    final previous = analyticsDay(
      parseAnalyticsDay(day)!.subtract(const Duration(days: 1)),
    );
    _db.execute('DELETE FROM analytics_runtime_key WHERE day < ?', [previous]);
  }

  /// The result of applying a batch of samples from one enrolled runtime
  /// ([source] is the worker node ID that authenticated the request).
  ({int applied, int duplicates, int rejected}) applyRuntimeBatch(
    String source,
    List<RuntimeSample> samples, {
    required DateTime receivedAt,
  }) {
    final received = receivedAt.toUtc().toIso8601String();
    var applied = 0;
    var duplicates = 0;
    var rejected = 0;
    _db.execute('BEGIN');
    try {
      for (final sample in samples) {
        // Same (source, boot, seq) seen before: a retry. Idempotent.
        final existing = _db.select(
          'SELECT 1 FROM analytics_runtime_receipt WHERE source=? AND boot=? AND seq=?',
          [source, sample.boot, sample.seq],
        );
        if (existing.isNotEmpty) {
          duplicates++;
          continue;
        }
        final current = _db.select(
          'SELECT boot, seq, received FROM analytics_runtime_boot WHERE source=?',
          [source],
        );
        if (current.isNotEmpty) {
          final boot = current.first['boot'] as String;
          final seq = current.first['seq'] as int;
          if (boot == sample.boot && sample.seq < seq) {
            // An older sample from the same boot arriving after a newer one
            // cannot replace it. Older than the live state, and its day
            // sets are already accounted for.
            rejected++;
            _db.execute(
              'INSERT OR IGNORE INTO analytics_runtime_receipt '
              '(source, boot, seq, received) VALUES (?, ?, ?, ?)',
              [source, sample.boot, sample.seq, received],
            );
            continue;
          }
          if (boot != sample.boot &&
              sample.at.isBefore(
                DateTime.parse(current.first['received'] as String),
              )) {
            rejected++;
            continue;
          }
        }
        // Structural consistency: the top-level counters must agree with
        // what the Worlds add up to, unless the sample said it truncated.
        var sumConnected = 0, sumReserved = 0, sumCapacity = 0;
        for (final w in sample.worlds) {
          sumConnected += w.connected;
          sumReserved += w.reserved;
          sumCapacity += w.capacity;
        }
        if (!sample.truncated &&
            (sample.connected != sumConnected ||
                sample.reserved != sumReserved ||
                sample.capacity != sumCapacity)) {
          rejected++;
          continue;
        }
        // Record the receipt first: the dedup entry and all effects are one
        // transaction.
        _db.execute(
          'INSERT INTO analytics_runtime_receipt (source, boot, seq, received) '
          'VALUES (?, ?, ?, ?)',
          [source, sample.boot, sample.seq, received],
        );
        // Is this the newest sample of the current boot (the live one)?
        final newest =
            current.isEmpty ||
            (current.first['boot'] as String) != sample.boot ||
            sample.seq > (current.first['seq'] as int);
        if (newest) {
          // A jump in sequence within one boot means samples never arrived:
          // a dropped report, not a reporting runtime. Count the missing
          // sequence numbers so an operator can see the loss; a new boot
          // starts from zero and carries no gap from the previous one.
          var gap = 0;
          if (current.isNotEmpty &&
              (current.first['boot'] as String) == sample.boot) {
            final previous = current.first['seq'] as int;
            if (sample.seq > previous + 1) gap = sample.seq - previous - 1;
          }
          _db.execute(
            'INSERT INTO analytics_runtime_boot '
            '(source, boot, seq, at, received, missed) '
            'VALUES (?, ?, ?, ?, ?, ?) '
            'ON CONFLICT(source) DO UPDATE SET boot=excluded.boot, '
            'seq=excluded.seq, at=excluded.at, received=excluded.received, '
            // Same boot: add to the count. A new boot starts at zero, so a
            // restart is not reported as a gap.
            'missed=CASE WHEN analytics_runtime_boot.boot = excluded.boot '
            'THEN analytics_runtime_boot.missed + excluded.missed ELSE 0 END',
            [
              source,
              sample.boot,
              sample.seq,
              sample.at.toIso8601String(),
              received,
              gap,
            ],
          );
          // Live: replace this source's worlds and accounts wholesale. A
          // complete empty sample therefore clears them to zero.
          _db.execute(
            'DELETE FROM analytics_runtime_live_world WHERE source=?',
            [source],
          );
          for (final w in sample.worlds) {
            _db.execute(
              'INSERT INTO analytics_runtime_live_world '
              '(source, world, game, connected, reserved, capacity) VALUES (?, ?, ?, ?, ?, ?)',
              [source, w.id, w.game, w.connected, w.reserved, w.capacity],
            );
          }
          _db.execute(
            'DELETE FROM analytics_runtime_live_account WHERE source=?',
            [source],
          );
          for (final account in sample.accounts) {
            _db.execute(
              'INSERT OR IGNORE INTO analytics_runtime_live_account '
              '(source, account) VALUES (?, ?)',
              [source, account],
            );
          }
          _db.execute(
            'DELETE FROM analytics_runtime_live_account_game WHERE source=?',
            [source],
          );
          for (final entry in sample.accountGames.entries) {
            for (final account in entry.value.connected) {
              _db.execute(
                'INSERT OR IGNORE INTO analytics_runtime_live_account_game '
                '(source, game, account) VALUES (?, ?, ?)',
                [source, entry.key, account],
              );
            }
          }
        }
        // Day sets: the connected keys and the since-last-seen deltas, so
        // a visit between two samples still counts for the day.
        for (final account in sample.accounts) {
          _db.execute(
            'INSERT OR IGNORE INTO analytics_runtime_seen (day, kind, key) '
            "VALUES (?, 'account', ?)",
            [sample.day, account],
          );
        }
        for (final account in sample.seen) {
          _db.execute(
            'INSERT OR IGNORE INTO analytics_runtime_seen (day, kind, key) '
            "VALUES (?, 'account', ?)",
            [sample.day, account],
          );
        }
        final used = <String>{
          for (final w in sample.worlds)
            if (w.connected > 0) w.id,
          ...sample.used,
        };
        for (final world in used) {
          _db.execute(
            'INSERT OR IGNORE INTO analytics_runtime_seen (day, kind, key) '
            "VALUES (?, 'world', ?)",
            [sample.day, world],
          );
        }
        // Per-game attribution of the Worlds used today. The game comes from
        // the sample: either the World's own entry (live) or `usedGames` (a
        // World that was used between samples). A World with no game is
        // counted installation-wide and for no game.
        final worldGame = <String, String>{
          for (final w in sample.worlds)
            if (w.connected > 0 && w.game != null) w.id: w.game!,
          ...sample.usedGames,
        };
        for (final entry in worldGame.entries) {
          if (!used.contains(entry.key)) continue;
          _db.execute(
            'INSERT OR IGNORE INTO analytics_runtime_game_seen '
            "(day, game, kind, key) VALUES (?, ?, 'world', ?)",
            [sample.day, entry.value, entry.key],
          );
        }
        // Per-game account sets: the account keys the runtime attributed to
        // each game, connected now and seen between samples. Both feed the
        // day's distinct-account count for that game, so a short visit counts.
        for (final entry in sample.accountGames.entries) {
          for (final key in {...entry.value.connected, ...entry.value.seen}) {
            _db.execute(
              'INSERT OR IGNORE INTO analytics_runtime_game_seen '
              "(day, game, kind, key) VALUES (?, ?, 'account', ?)",
              [sample.day, entry.key, key],
            );
          }
        }
        // Per-game slots at this boundary: a World's connected count is
        // attributed to its game, so the per-game sum across sources at one
        // boundary is that game's simultaneous slots.
        final byGame = <String, int>{};
        for (final w in sample.worlds) {
          final game = w.game;
          if (game == null || w.connected <= 0) continue;
          byGame[game] = (byGame[game] ?? 0) + w.connected;
        }
        for (final entry in byGame.entries) {
          _db.execute(
            'INSERT INTO analytics_runtime_game_boundary '
            '(at, source, game, connected) VALUES (?, ?, ?, ?) '
            'ON CONFLICT(at, source, game) DO UPDATE SET '
            'connected=excluded.connected',
            [sample.at.toIso8601String(), source, entry.key, entry.value],
          );
        }
        // The boundary sample is keyed by the reported sample time, which is
        // aligned by the runtime. Two sources reporting the same boundary
        // land on the same row of the boundary table.
        _db.execute(
          'INSERT INTO analytics_runtime_boundary '
          '(at, source, connected, reserved) VALUES (?, ?, ?, ?) '
          'ON CONFLICT(at, source) DO UPDATE SET connected=excluded.connected, '
          'reserved=excluded.reserved',
          [
            sample.at.toIso8601String(),
            source,
            sample.connected,
            sample.reserved,
          ],
        );
        applied++;
      }
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
    return (applied: applied, duplicates: duplicates, rejected: rejected);
  }

  /// Sequence numbers a source skipped within its current boot: samples that
  /// never arrived. A dropped report is the usual cause; a restarted runtime
  /// has a new boot and starts from zero, so a restart is not a gap.
  int runtimeMissedSequences(String source) {
    final rows = _db.select(
      'SELECT missed FROM analytics_runtime_boot WHERE source=?',
      [source],
    );
    return rows.isEmpty ? 0 : rows.first['missed'] as int;
  }

  /// Live totals across enrolled sources whose last report is within
  /// [staleAfter] of [now]. Returns null when no source is fresh: unknown,
  /// not zero. A fresh source with an empty sample contributes zero.
  ({int accounts, int occupiedWorlds, int slots, int sources})? runtimeLive(
    DateTime now, {
    Duration staleAfter = const Duration(seconds: 45),
  }) {
    final cutoff = now.toUtc().subtract(staleAfter).toIso8601String();
    final fresh = _db.select(
      'SELECT source FROM analytics_runtime_boot WHERE received >= ?',
      [cutoff],
    );
    if (fresh.isEmpty) return null;
    final sources = {for (final row in fresh) row['source'] as String};
    final placeholders = List.filled(sources.length, '?').join(',');
    final args = sources.toList();
    final accounts =
        _db
                .select(
                  'SELECT COUNT(DISTINCT account) AS n FROM analytics_runtime_live_account '
                  'WHERE source IN ($placeholders)',
                  args,
                )
                .first['n']
            as int;
    final slots =
        _db
                .select(
                  'SELECT COALESCE(SUM(connected), 0) AS n FROM analytics_runtime_live_world '
                  'WHERE source IN ($placeholders)',
                  args,
                )
                .first['n']
            as int;
    final occupied =
        _db
                .select(
                  'SELECT COUNT(DISTINCT world) AS n FROM analytics_runtime_live_world '
                  'WHERE source IN ($placeholders) AND connected > 0',
                  args,
                )
                .first['n']
            as int;
    return (
      accounts: accounts,
      occupiedWorlds: occupied,
      slots: slots,
      sources: sources.length,
    );
  }

  /// Connected player slots in managed worlds, grouped by catalog AT URI.
  Map<String, int> runtimePlayingNowByGame(DateTime now) {
    final cutoff = now.toUtc().subtract(const Duration(seconds: 45));
    return {
      for (final row in _db.select(
        'SELECT game, SUM(connected) AS playing FROM analytics_runtime_live_world '
        'JOIN analytics_runtime_boot USING (source) '
        'WHERE received >= ? AND at >= ? AND game IS NOT NULL AND connected > 0 GROUP BY game',
        List.filled(2, cutoff.toIso8601String()),
      ))
        row['game'] as String: row['playing'] as int,
    };
  }

  /// The highest boundary total of connected slots: for each aligned
  /// boundary, the sum across the sources that reported it, then the max.
  /// Never a sum of per-source peaks.
  int? peakRuntimeSlots(AnalyticsDay day) {
    final start = parseAnalyticsDay(day)!.toIso8601String();
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    final rows = _db.select(
      'SELECT MAX(total) AS n FROM ('
      'SELECT SUM(connected) AS total FROM analytics_runtime_boundary '
      'WHERE at >= ? AND at < ? GROUP BY at)',
      [start, end],
    );
    final n = rows.first['n'];
    return n is int ? n : null;
  }

  /// Distinct keys seen on [day] for [kind].
  int runtimeSeenCount(AnalyticsDay day, String kind) {
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM analytics_runtime_seen WHERE day=? AND kind=?',
      [day, kind],
    );
    return rows.first['n'] as int;
  }

  /// Distinct World keys used on [day] for [game]. Only Worlds the runtime
  /// attributed to that game are counted.
  int runtimeGameWorldsUsed(AnalyticsDay day, String game) {
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM analytics_runtime_game_seen '
      "WHERE day=? AND game=? AND kind='world'",
      [day, game],
    );
    return rows.first['n'] as int;
  }

  /// Distinct account keys observed in [game] on [day]: the connected keys
  /// plus the keys seen between samples.
  int runtimeGameAccountsSeen(AnalyticsDay day, String game) {
    final rows = _db.select(
      'SELECT COUNT(*) AS n FROM analytics_runtime_game_seen '
      "WHERE day=? AND game=? AND kind='account'",
      [day, game],
    );
    return rows.first['n'] as int;
  }

  /// The highest per-boundary total of connected slots for [game] on [day]:
  /// the sum across the sources that reported that game at each aligned
  /// boundary, then the max. Never a sum of per-source peaks.
  int? peakRuntimeGameSlots(AnalyticsDay day, String game) {
    final start = parseAnalyticsDay(day)!.toIso8601String();
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    final rows = _db.select(
      'SELECT MAX(total) AS n FROM ('
      'SELECT SUM(connected) AS total FROM analytics_runtime_game_boundary '
      'WHERE at >= ? AND at < ? AND game=? GROUP BY at)',
      [start, end, game],
    );
    final n = rows.first['n'];
    return n is int ? n : null;
  }

  /// Per-minute per-game live levels: the latest level recorded for [game]
  /// on [day], bounded to the day so a day with no sample is null rather
  /// than a carry-over. `worlds` is occupied Worlds, `slots` open slots.
  ({int worlds, int slots, int accounts})? runtimeGameLevelAtEndOf(
    AnalyticsDay day,
    String game,
  ) {
    final start = parseAnalyticsDay(day)!.toIso8601String();
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    final rows = _db.select(
      'SELECT worlds, slots, accounts FROM analytics_runtime_game_level '
      'WHERE game=? AND at >= ? AND at < ? ORDER BY at DESC LIMIT 1',
      [game, start, end],
    );
    if (rows.isEmpty) return null;
    return (
      worlds: rows.first['worlds'] as int,
      slots: rows.first['slots'] as int,
      accounts: rows.first['accounts'] as int,
    );
  }

  void writeRuntimeGameLevel(
    DateTime at,
    String game, {
    required int worlds,
    required int slots,
    required int accounts,
  }) {
    final key = _minuteKey(at);
    _db.execute(
      'INSERT INTO analytics_runtime_game_level '
      '(at, game, worlds, slots, accounts) VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(at, game) DO UPDATE SET worlds=excluded.worlds, '
      'slots=excluded.slots, accounts=excluded.accounts',
      [key, game, worlds, slots, accounts],
    );
  }

  /// Live per-game totals: occupied Worlds, open slots and distinct connected
  /// accounts across the fresh sources, for one game. Shaped like
  /// [runtimeLive] but per game.
  ({int occupiedWorlds, int slots, int accounts})? runtimeGameLive(
    String game,
    DateTime now, {
    Duration staleAfter = const Duration(seconds: 45),
  }) {
    final cutoff = now.toUtc().subtract(staleAfter).toIso8601String();
    final fresh = _db.select(
      'SELECT source FROM analytics_runtime_boot WHERE received >= ?',
      [cutoff],
    );
    if (fresh.isEmpty) return null;
    final sources = [for (final row in fresh) row['source'] as String];
    final placeholders = List.filled(sources.length, '?').join(',');
    final rows = _db.select(
      'SELECT COUNT(DISTINCT world) AS occupied, '
      'COALESCE(SUM(connected), 0) AS slots '
      'FROM analytics_runtime_live_world '
      'WHERE source IN ($placeholders) AND game=? AND connected > 0',
      [...sources, game],
    );
    final accounts =
        _db
                .select(
                  'SELECT COUNT(DISTINCT account) AS n '
                  'FROM analytics_runtime_live_account_game '
                  'WHERE source IN ($placeholders) AND game=?',
                  [...sources, game],
                )
                .first['n']
            as int;
    return (
      occupiedWorlds: rows.first['occupied'] as int,
      slots: rows.first['slots'] as int,
      accounts: accounts,
    );
  }

  void writeRuntimeGameDaily(
    AnalyticsDay day,
    String game,
    AnalyticsMetric metric,
    int? value,
    AnalyticsCoverage coverage, {
    bool finalize = false,
  }) {
    if (finalize) {
      _db.execute(
        'INSERT INTO analytics_runtime_game_daily '
        '(day, game, metric, value, coverage) VALUES (?, ?, ?, ?, ?) '
        'ON CONFLICT(day, game, metric) DO UPDATE SET '
        'value=excluded.value, coverage=excluded.coverage',
        [day, game, metric.wireValue, value, coverage.wireValue],
      );
      return;
    }
    _db.execute(
      'INSERT INTO analytics_runtime_game_daily '
      '(day, game, metric, value, coverage) VALUES (?, ?, ?, ?, ?) '
      'ON CONFLICT(day, game, metric) DO UPDATE SET value=excluded.value, '
      'coverage=CASE WHEN analytics_runtime_game_daily.coverage = ? '
      'THEN analytics_runtime_game_daily.coverage ELSE excluded.coverage END',
      [
        day,
        game,
        metric.wireValue,
        value,
        coverage.wireValue,
        AnalyticsCoverage.partial.wireValue,
      ],
    );
  }

  ({int? value, AnalyticsCoverage coverage})? runtimeGameDaily(
    AnalyticsDay day,
    String game,
    AnalyticsMetric metric,
  ) {
    final rows = _db.select(
      'SELECT value, coverage FROM analytics_runtime_game_daily '
      'WHERE day=? AND game=? AND metric=?',
      [day, game, metric.wireValue],
    );
    if (rows.isEmpty) return null;
    final coverage = AnalyticsCoverage.values.firstWhere(
      (c) => c.wireValue == rows.first['coverage'],
      orElse: () => AnalyticsCoverage.unavailable,
    );
    return (value: rows.first['value'] as int?, coverage: coverage);
  }

  /// The games with fresh live runtime data near [now]: the distinct `game`
  /// values on live World rows of the fresh sources. A game with no fresh
  /// source is unknown, not zero.
  Set<String> runtimeLiveGames(
    DateTime now, {
    Duration staleAfter = const Duration(seconds: 45),
  }) {
    final cutoff = now.toUtc().subtract(staleAfter).toIso8601String();
    return {
      for (final row in _db.select(
        'SELECT DISTINCT lw.game AS game FROM analytics_runtime_live_world lw '
        'JOIN analytics_runtime_boot b USING (source) '
        'WHERE b.received >= ? AND lw.game IS NOT NULL',
        [cutoff],
      ))
        row['game'] as String,
    };
  }

  /// Every game with a per-game row on [day] (a seen World or a boundary
  /// report). The rollup uses it to know which games to write day rows for.
  Set<String> runtimeGamesOnDay(AnalyticsDay day) {
    final start = parseAnalyticsDay(day)!.toIso8601String();
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    return {
      for (final row in _db.select(
        'SELECT game FROM analytics_runtime_game_seen WHERE day=? '
        'UNION '
        'SELECT game FROM analytics_runtime_game_boundary '
        'WHERE at >= ? AND at < ?',
        [day, start, end],
      ))
        row['game'] as String,
    };
  }

  /// Whether any runtime sample mentioned [game] on [day]: a boundary row or
  /// a seen World. A day with no such row is `unavailable`, never zero.
  bool runtimeGameObservedDay(AnalyticsDay day, String game) {
    final seen = _db.select(
      'SELECT 1 FROM analytics_runtime_game_seen WHERE day=? AND game=? LIMIT 1',
      [day, game],
    );
    if (seen.isNotEmpty) return true;
    final rows = _db.select(
      'SELECT 1 FROM analytics_runtime_game_boundary '
      'WHERE game=? AND at >= ? AND at < ? LIMIT 1',
      [
        game,
        parseAnalyticsDay(day)!.toIso8601String(),
        parseAnalyticsDay(day)!.add(const Duration(days: 1)).toIso8601String(),
      ],
    );
    return rows.isNotEmpty;
  }

  /// The earliest day any runtime sample mentions; null when there are
  /// none. The runtime rollup uses it to know where to start finalizing.
  String? earliestRuntimeDay() {
    final rows = _db.select(
      'SELECT MIN(day) AS day FROM ('
      'SELECT substr(at, 1, 10) AS day FROM analytics_runtime_boundary '
      'UNION ALL SELECT day FROM analytics_runtime_seen)',
    );
    final day = rows.first['day'];
    return day is String ? day : null;
  }

  /// The sources that reported a sample on [day]. Used to decide whether a
  /// closed day was covered by every runtime the installation expects.
  Set<String> runtimeSourcesOnDay(AnalyticsDay day) {
    final start = parseAnalyticsDay(day)!.toIso8601String();
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    return {
      for (final row in _db.select(
        'SELECT DISTINCT source FROM analytics_runtime_boundary '
        'WHERE at >= ? AND at < ?',
        [start, end],
      ))
        row['source'] as String,
    };
  }

  /// Whether any runtime sample mentions [day] at all (a boundary sample or
  /// a seen key). A day with no sample is `unavailable`, never zero.
  bool runtimeObservedDay(AnalyticsDay day) {
    final rows = _db.select(
      'SELECT 1 FROM analytics_runtime_boundary WHERE at >= ? AND at < ? LIMIT 1',
      [
        parseAnalyticsDay(day)!.toIso8601String(),
        parseAnalyticsDay(day)!.add(const Duration(days: 1)).toIso8601String(),
      ],
    );
    if (rows.isNotEmpty) return true;
    final seen = _db.select(
      'SELECT 1 FROM analytics_runtime_seen WHERE day=? LIMIT 1',
      [day],
    );
    return seen.isNotEmpty;
  }

  void writeRuntimeLevel(
    DateTime at, {
    required int accounts,
    required int worlds,
    required int slots,
  }) {
    final key = _minuteKey(at);
    _db.execute(
      'INSERT INTO analytics_runtime_level (at, accounts, worlds, slots) '
      'VALUES (?, ?, ?, ?) '
      'ON CONFLICT(at) DO UPDATE SET accounts=excluded.accounts, '
      'worlds=excluded.worlds, slots=excluded.slots',
      [key, accounts, worlds, slots],
    );
  }

  /// The last runtime level recorded during [day]. Bounded to the day: a
  /// day with no runtime sample at all is `unavailable`, never a carry-over
  /// of an earlier day's closing level.
  ({int accounts, int worlds, int slots})? runtimeLevelAtEndOf(
    AnalyticsDay day,
  ) {
    final start = parseAnalyticsDay(day)!.toIso8601String();
    final end = parseAnalyticsDay(
      day,
    )!.add(const Duration(days: 1)).toIso8601String();
    final rows = _db.select(
      'SELECT accounts, worlds, slots FROM analytics_runtime_level '
      'WHERE at >= ? AND at < ? ORDER BY at DESC LIMIT 1',
      [start, end],
    );
    if (rows.isEmpty) return null;
    return (
      accounts: rows.first['accounts'] as int,
      worlds: rows.first['worlds'] as int,
      slots: rows.first['slots'] as int,
    );
  }

  void writeRuntimeDaily(
    AnalyticsDay day,
    AnalyticsMetric metric,
    int? value,
    AnalyticsCoverage coverage, {
    bool finalize = false,
  }) {
    if (finalize) {
      _db.execute(
        'INSERT INTO analytics_runtime_daily (day, metric, value, coverage) '
        'VALUES (?, ?, ?, ?) ON CONFLICT(day, metric) DO UPDATE SET '
        'value=excluded.value, coverage=excluded.coverage',
        [day, metric.wireValue, value, coverage.wireValue],
      );
      return;
    }
    _db.execute(
      'INSERT INTO analytics_runtime_daily (day, metric, value, coverage) '
      'VALUES (?, ?, ?, ?) ON CONFLICT(day, metric) DO UPDATE SET '
      'value=excluded.value, '
      'coverage=CASE WHEN analytics_runtime_daily.coverage = ? '
      'THEN analytics_runtime_daily.coverage ELSE excluded.coverage END',
      [
        day,
        metric.wireValue,
        value,
        coverage.wireValue,
        AnalyticsCoverage.partial.wireValue,
      ],
    );
  }

  ({int? value, AnalyticsCoverage coverage})? runtimeDaily(
    AnalyticsDay day,
    AnalyticsMetric metric,
  ) {
    final rows = _db.select(
      'SELECT value, coverage FROM analytics_runtime_daily WHERE day=? AND metric=?',
      [day, metric.wireValue],
    );
    if (rows.isEmpty) return null;
    final coverage = AnalyticsCoverage.values.firstWhere(
      (c) => c.wireValue == rows.first['coverage'],
      orElse: () => AnalyticsCoverage.unavailable,
    );
    return (value: rows.first['value'] as int?, coverage: coverage);
  }

  /// Prunes runtime receipt keys and live state past retention. Live rows
  /// are kept only for fresh sources within the stale window; day sets and
  /// daily rows follow the same retention as the other sources.
  void pruneRuntime(
    DateTime now, {
    Duration staleAfter = const Duration(seconds: 45),
  }) {
    final utc = now.toUtc();
    final liveCutoff = utc.subtract(staleAfter).toIso8601String();
    final stale = _db.select(
      'SELECT source FROM analytics_runtime_boot WHERE received < ?',
      [liveCutoff],
    );
    for (final row in stale) {
      final source = row['source'] as String;
      _db.execute('DELETE FROM analytics_runtime_live_world WHERE source=?', [
        source,
      ]);
      _db.execute('DELETE FROM analytics_runtime_live_account WHERE source=?', [
        source,
      ]);
      _db.execute(
        'DELETE FROM analytics_runtime_live_account_game WHERE source=?',
        [source],
      );
      _db.execute('DELETE FROM analytics_runtime_boot WHERE source=?', [
        source,
      ]);
    }
    final receiptCutoff = utc.subtract(playEventRetention).toIso8601String();
    _db.execute('DELETE FROM analytics_runtime_receipt WHERE received < ?', [
      receiptCutoff,
    ]);
    _db.execute('DELETE FROM analytics_runtime_boundary WHERE at < ?', [
      utc.subtract(worldSnapshotRetention).toIso8601String(),
    ]);
    _db.execute('DELETE FROM analytics_runtime_level WHERE at < ?', [
      _minuteKey(utc.subtract(worldSnapshotRetention)),
    ]);
    _db.execute('DELETE FROM analytics_runtime_game_boundary WHERE at < ?', [
      utc.subtract(worldSnapshotRetention).toIso8601String(),
    ]);
    _db.execute('DELETE FROM analytics_runtime_game_level WHERE at < ?', [
      _minuteKey(utc.subtract(worldSnapshotRetention)),
    ]);
    final dayCutoff = analyticsDay(utc.subtract(dailyRetention));
    _db.execute('DELETE FROM analytics_runtime_seen WHERE day < ?', [
      dayCutoff,
    ]);
    _db.execute('DELETE FROM analytics_runtime_daily WHERE day < ?', [
      dayCutoff,
    ]);
    _db.execute('DELETE FROM analytics_runtime_game_seen WHERE day < ?', [
      dayCutoff,
    ]);
    _db.execute('DELETE FROM analytics_runtime_game_daily WHERE day < ?', [
      dayCutoff,
    ]);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _db.dispose();
  }
}
