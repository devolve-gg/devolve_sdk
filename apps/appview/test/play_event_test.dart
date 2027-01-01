// Browser play events: the codec is the trust boundary, and the store
// deduplicates on (launch, kind) so a retried batch cannot double count.
import 'dart:convert';

import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:multiformats/multiformats.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const _did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _game = 'at://$_did/gg.devolve.game.catalog/3kzaaaaaaaaaa';
// bafyrei + 52 base-32 characters.
const _cid =
    'bafyreiaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _launch = '0123456789abcdef0123456789abcdef';
final _received = DateTime.utc(2026, 12, 3, 12);

Map<String, Object?> _event({
  String launch = _launch,
  String kind = 'launch',
  String game = _game,
  String cid = _cid,
  int? entryMs,
  int? loadMs,
  String? failure,
}) => {
  'launch': launch,
  'kind': kind,
  'game': game,
  'cid': cid,
  'entryMs': ?entryMs,
  'loadMs': ?loadMs,
  'failure': ?failure,
};

PlayBatch? _decode(List<Object?> events, {int v = 1}) {
  final list = [for (final e in events) jsonEncode(e)].join(',');
  return decodePlayBatch(
    '{"v": $v, "events": [$list]}',
    receivedAt: _received,
  );
}

void main() {
  group('decodePlayEvent', () {
    test('accepts each kind with its own fields', () {
      expect(
        decodePlayEvent(_event(kind: 'launch')),
        (
          launch: _launch,
          kind: PlayEventKind.launch,
          game: _game,
          cid: _cid,
          entryMs: null,
          loadMs: null,
          failure: null,
        ),
      );
      expect(
        decodePlayEvent(_event(kind: 'loaded', entryMs: 120, loadMs: 800))
            ?.loadMs,
        800,
      );
      expect(
        decodePlayEvent(_event(kind: 'play'))?.kind,
        PlayEventKind.play,
      );
      expect(
        decodePlayEvent(_event(kind: 'failed', failure: 'entry_status'))
            ?.failure,
        PlayFailure.entryStatus,
      );
    });

    test('rejects a malformed launch, game, cid or kind', () {
      expect(decodePlayEvent(_event(launch: 'short')), isNull);
      expect(decodePlayEvent(_event(launch: 'A' * 32)), isNull);
      expect(decodePlayEvent(_event(game: 'https://example.com')), isNull);
      // The collection is .catalog; a .listing URI is not a catalog record.
      expect(
        decodePlayEvent(
          _event(game: 'at://$_did/gg.devolve.game.listing/3kzaaaaaaaaaa'),
        ),
        isNull,
      );
      expect(decodePlayEvent(_event(cid: 'bafybei${'a' * 52}')), isNull);
      expect(decodePlayEvent(_event(cid: 'not a cid')), isNull);
      expect(decodePlayEvent(_event(kind: 'purchase')), isNull);
    });

    test('rejects a non-map', () {
      expect(decodePlayEvent(null), isNull);
      expect(decodePlayEvent('launch'), isNull);
      expect(decodePlayEvent([_event()]), isNull);
    });

    test('a failure is required on failed and refused elsewhere', () {
      expect(decodePlayEvent(_event(kind: 'failed')), isNull);
      expect(
        decodePlayEvent(_event(kind: 'failed', failure: 'made_up')),
        isNull,
      );
      expect(
        decodePlayEvent(_event(kind: 'play', failure: 'entry_fetch')),
        isNull,
      );
    });

    test('durations out of range reject; on the wrong kind they are dropped', () {
      // Present but invalid is rejected on every kind, even ones that
      // would otherwise drop the field: a broken clock is not a missing
      // field.
      expect(decodePlayEvent(_event(kind: 'loaded', loadMs: -1)), isNull);
      expect(
        decodePlayEvent(_event(kind: 'loaded', loadMs: playMaxDurationMs + 1)),
        isNull,
      );
      // Untyped, as a hand-rolled client would send it.
      expect(decodePlayEvent({..._event(kind: 'loaded'), 'loadMs': 'fast'}), isNull);
      expect(decodePlayEvent({..._event(kind: 'loaded'), 'loadMs': 1.5}), isNull);
      expect(decodePlayEvent(_event(kind: 'play', entryMs: -5)), isNull);
      expect(
        decodePlayEvent(_event(kind: 'loaded', loadMs: playMaxDurationMs))
            ?.loadMs,
        playMaxDurationMs,
      );
      // Valid but on the wrong kind: accepted, the field is ignored.
      final play = decodePlayEvent(_event(kind: 'play', loadMs: 999));
      expect(play?.kind, PlayEventKind.play);
      expect(play?.loadMs, isNull);
      expect(play?.entryMs, isNull);
    });
  });

  group('decodePlayBatch', () {
    test('accepts a well-formed batch and stamps receipt time', () {
      final batch = _decode([
        _event(kind: 'launch'),
        _event(kind: 'loaded', entryMs: 90, loadMs: 700),
      ]);
      expect(batch, isNotNull);
      expect(batch!.events, hasLength(2));
      expect(batch.receivedAt, _received);
    });

    test('rejects the whole batch when one event is bad', () {
      expect(
        _decode([_event(kind: 'launch'), _event(kind: 'nope')]),
        isNull,
      );
    });

    test('rejects an empty list, an oversize list, a bad version, and junk', () {
      expect(_decode([]), isNull);
      expect(_decode(List.filled(playMaxBatch + 1, _event())), isNull);
      expect(_decode([_event()], v: 2), isNull);
      expect(
        decodePlayBatch('not json', receivedAt: _received),
        isNull,
      );
      expect(decodePlayBatch('[]', receivedAt: _received), isNull);
      expect(
        decodePlayBatch('{"v":1,"events":{}}', receivedAt: _received),
        isNull,
      );
    });

    test('rejects a body over the byte limit', () {
      final pad = 'x' * playMaxBodyBytes;
      expect(
        decodePlayBatch(
          '{"v":1,"events":[],"pad":"$pad"}',
          receivedAt: _received,
        ),
        isNull,
      );
    });
  });

  group('encodePlayBatch', () {
    test('round-trips through the decoder', () {
      final events = [
        (
          launch: _launch,
          kind: PlayEventKind.failed,
          game: _game,
          cid: _cid,
          entryMs: 1500,
          loadMs: null,
          failure: PlayFailure.entryFetch,
        ),
      ];
      final body = encodePlayBatch(events);
      final back = decodePlayBatch(body, receivedAt: _received);
      expect(back?.events, events);
      // Only present fields are written.
      expect(body.contains('"loadMs"'), isFalse);
    });
  });

  group('AnalyticsStore play events', () {
    late AnalyticsStore store;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12);
      store = AnalyticsStore.inMemory(now: () => now);
    });

    tearDown(() => store.close());

    int store_(List<PlayEvent> events, {DateTime? at}) => store
        .storePlayBatch((events: events, receivedAt: at ?? now));

    test('stores a batch and deduplicates on (launch, kind)', () {
      final launch = (
        launch: _launch,
        kind: PlayEventKind.launch,
        game: _game,
        cid: _cid,
        entryMs: null,
        loadMs: null,
        failure: null,
      );
      final loaded = (
        launch: _launch,
        kind: PlayEventKind.loaded,
        game: _game,
        cid: _cid,
        entryMs: 100,
        loadMs: 900,
        failure: null,
      );
      expect(store_([launch, loaded]), 2);
      // The same batch again, as a retry would send it: nothing new.
      expect(store_([launch, loaded]), 0);
      expect(store.playEventsForDay('2026-12-03'), hasLength(2));
      expect(store.hasPlayLaunch(_launch), isTrue);
      expect(store.hasPlayLaunch('f' * 32), isFalse);
    });

    test('a different launch with the same kind is a new row', () {
      final a = (
        launch: _launch,
        kind: PlayEventKind.play,
        game: _game,
        cid: _cid,
        entryMs: null,
        loadMs: null,
        failure: null,
      );
      final b = (
        launch: 'f' * 32,
        kind: PlayEventKind.play,
        game: _game,
        cid: _cid,
        entryMs: null,
        loadMs: null,
        failure: null,
      );
      expect(store_([a, b]), 2);
    });

    test('dates an event by receipt time, not by any client field', () {
      store_([
        (
          launch: _launch,
          kind: PlayEventKind.launch,
          game: _game,
          cid: _cid,
          entryMs: null,
          loadMs: null,
          failure: null,
        ),
      ], at: DateTime.utc(2026, 12, 3, 23, 59, 59));
      store_([
        (
          launch: 'f' * 32,
          kind: PlayEventKind.launch,
          game: _game,
          cid: _cid,
          entryMs: null,
          loadMs: null,
          failure: null,
        ),
      ], at: DateTime.utc(2026, 12, 4, 0, 0, 1));
      expect(store.playEventsForDay('2026-12-03'), hasLength(1));
      expect(store.playEventsForDay('2026-12-04'), hasLength(1));
    });

    test('loadBucket uses the first bound a value does not exceed', () {
      expect(AnalyticsStore.loadBucket(0), 0);
      expect(AnalyticsStore.loadBucket(250), 0);
      expect(AnalyticsStore.loadBucket(251), 1);
      expect(AnalyticsStore.loadBucket(1000), 2);
      expect(AnalyticsStore.loadBucket(60000), AnalyticsStore.loadBucketsMs.length - 1);
      expect(AnalyticsStore.loadBucket(60001), AnalyticsStore.loadBucketsMs.length);
    });

    test('writePlayDaily overwrites and round-trips the histogram', () {
      const hist = [3, 5, 1, 0, 0, 0, 0, 0, 0, 0];
      store.writePlayDaily('2026-12-03', (
        game: _game,
        launches: 9,
        loaded: 9,
        plays: 6,
        failed: 0,
        unresolved: 0,
        hist: hist,
        coverage: AnalyticsCoverage.complete,
      ));
      store.writePlayDaily('2026-12-03', (
        game: _game,
        launches: 10,
        loaded: 10,
        plays: 7,
        failed: 0,
        unresolved: 0,
        hist: hist,
        coverage: AnalyticsCoverage.complete,
      ));
      final row = store.playDaily('2026-12-03', _game)!;
      expect(row.launches, 10);
      expect(row.hist, hist);
      expect(store.playDailyForDay('2026-12-03'), hasLength(1));
      expect(store.playDaily('2026-12-03', 'at://other'), isNull);
    });

    test('prunePlayEvents removes raw events but keeps day summaries', () {
      store_([
        (
          launch: _launch,
          kind: PlayEventKind.launch,
          game: _game,
          cid: _cid,
          entryMs: null,
          loadMs: null,
          failure: null,
        ),
      ]);
      store.writePlayDaily('2026-12-03', (
        game: _game,
        launches: 1,
        loaded: 0,
        plays: 0,
        failed: 0,
        unresolved: 1,
        hist: List.filled(AnalyticsStore.loadBucketsMs.length + 1, 0),
        coverage: AnalyticsCoverage.complete,
      ));
      // 23 hours later: still within the retention window.
      now = now.add(const Duration(hours: 23));
      store.prunePlayEvents();
      expect(store.playEventsForDay('2026-12-03'), hasLength(1));
      // 25 hours later: the events go, the summary stays.
      now = now.add(const Duration(hours: 2));
      store.prunePlayEvents();
      expect(store.playEventsForDay('2026-12-03'), isEmpty);
      expect(store.playDaily('2026-12-03', _game)?.launches, 1);
    });
  });

  group('PlayRollup', () {
    late AnalyticsStore store;
    late PlayRollup rollup;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12);
      store = AnalyticsStore.inMemory(now: () => now);
      rollup = PlayRollup(store: store, now: () => now);
    });

    tearDown(() => store.close());

    PlayEvent ev(
      String launch,
      PlayEventKind kind, {
      String game = _game,
      int? loadMs,
      PlayFailure? failure,
    }) => (
      launch: launch,
      kind: kind,
      game: game,
      cid: _cid,
      entryMs: kind == PlayEventKind.loaded ? 100 : null,
      loadMs: loadMs,
      failure: failure,
    );

    void receive(Iterable<PlayEvent> events, {DateTime? at}) => store
        .storePlayBatch((events: events.toList(), receivedAt: at ?? now));

    PlayDailyRow? summary(String game) =>
        store.playDaily('2026-12-03', game);

    PlayEventRow row(
      String launch,
      PlayEventKind kind, {
      required String game,
      DateTime? received,
    }) => (
      launch: launch,
      kind: kind,
      game: game,
      cid: _cid,
      received: received ?? DateTime.utc(2026, 12, 3, 12),
      entryMs: null,
      loadMs: null,
      failure: null,
    );

    test('a full launch: launch, loaded, play', () {
      receive([ev(_launch, PlayEventKind.launch)]);
      receive([
        ev(_launch, PlayEventKind.loaded, loadMs: 700),
        ev(_launch, PlayEventKind.play),
      ]);
      rollup.tick('2026-12-03');
      final s = summary(_game)!;
      expect(s.launches, 1);
      expect(s.loaded, 1);
      expect(s.plays, 1);
      expect(s.failed, 0);
      expect(s.unresolved, 0);
      // 700ms lands in the 1000ms bucket.
      expect(s.hist[2], 1);
      expect(s.coverage, AnalyticsCoverage.partial);
    });

    test('a failed launch counts as failed, not unresolved', () {
      receive([ev(_launch, PlayEventKind.launch)]);
      receive([
        ev(_launch, PlayEventKind.failed, failure: PlayFailure.entryStatus),
      ]);
      rollup.tick('2026-12-03');
      final s = summary(_game)!;
      expect(s.failed, 1);
      expect(s.unresolved, 0);
    });

    test('a young launch with no outcome is open, not unresolved', () {
      receive([ev(_launch, PlayEventKind.launch)]);
      now = now.add(const Duration(seconds: 30));
      rollup.tick('2026-12-03');
      final s = summary(_game)!;
      expect(s.launches, 1);
      expect(s.unresolved, 0);
    });

    test('a launch older than the window with no outcome is unresolved', () {
      receive([ev(_launch, PlayEventKind.launch)]);
      now = now.add(AnalyticsStore.playUnresolvedAfter);
      now = now.add(const Duration(seconds: 1));
      rollup.tick('2026-12-03');
      final s = summary(_game)!;
      expect(s.launches, 1);
      expect(s.unresolved, 1);
    });

    test('summarize is pure and groups per game', () {
      final rows = PlayRollup.summarize(
        [
          row(_launch, PlayEventKind.launch, game: _game),
          row(_launch, PlayEventKind.play, game: _game),
          row('f' * 32, PlayEventKind.launch, game: 'at://other/game'),
        ],
        now: DateTime.utc(2026, 12, 3, 12, 10),
      );
      // Sorted by URI: "at://did:…" comes before "at://other…".
      expect(rows.map((r) => r.game), [_game, 'at://other/game']);
      expect(rows.first.plays, 1);
      expect(rows.first.unresolved, 0);
      expect(rows.last.launches, 1);
      expect(rows.last.unresolved, 1); // 10 minutes old, no outcome
    });

    test('a launch spanning midnight belongs to the day it was received', () {
      // 23:59:50 on the 3rd.
      receive(
        [ev(_launch, PlayEventKind.launch)],
        at: DateTime.utc(2026, 12, 3, 23, 59, 50),
      );
      // The play arrives after midnight but is stored on its launch's day.
      receive(
        [ev(_launch, PlayEventKind.play)],
        at: DateTime.utc(2026, 12, 4, 0, 0, 3),
      );
      expect(store.playEventsForDay('2026-12-03'), hasLength(2));
      expect(store.playEventsForDay('2026-12-04'), isEmpty);

      // The rollup on the 4th finalizes the 3rd, and the play is there.
      now = DateTime.utc(2026, 12, 4, 0, 5);
      rollup.tick('2026-12-04');
      final third = summary(_game)!;
      expect(third.launches, 1);
      expect(third.plays, 1);
      expect(third.unresolved, 0);
      expect(third.coverage, AnalyticsCoverage.complete);
      // Nothing was invented for the 4th.
      expect(store.playDaily('2026-12-04', _game), isNull);
    });

    test('a launch event arriving after its own later stages adopts their day', () {
      receive(
        [ev(_launch, PlayEventKind.play)],
        at: DateTime.utc(2026, 12, 4, 0, 0, 3),
      );
      receive(
        [ev(_launch, PlayEventKind.launch)],
        at: DateTime.utc(2026, 12, 4, 0, 0, 4),
      );
      // Both on the 4th: the launch is whole, on one day.
      expect(store.playEventsForDay('2026-12-04'), hasLength(2));
      expect(store.playEventsForDay('2026-12-03'), isEmpty);
    });

    test('finalizes a closed day with complete coverage and prunes', () {
      receive([ev(_launch, PlayEventKind.launch)], at: DateTime.utc(2026, 12, 3, 10));
      receive([ev(_launch, PlayEventKind.play)], at: DateTime.utc(2026, 12, 3, 10, 0, 5));
      rollup.tick('2026-12-03');
      expect(store.playDaily('2026-12-03', _game)!.coverage, AnalyticsCoverage.partial);

      now = DateTime.utc(2026, 12, 4, 0, 5);
      rollup.tick('2026-12-04');
      expect(rollup.lastTick!.finalized, ['2026-12-03']);
      expect(store.playDaily('2026-12-03', _game)!.coverage, AnalyticsCoverage.complete);
      // Raw events are still within retention; they go at 24h.
      expect(store.playEventsForDay('2026-12-03'), hasLength(2));
      now = DateTime.utc(2026, 12, 5, 12);
      rollup.tick('2026-12-05');
      expect(store.playEventsForDay('2026-12-03'), isEmpty);
      // The finalized summary survives its events.
      expect(store.playDaily('2026-12-03', _game)!.plays, 1);
    });

    test('never invents a day before measurement began', () {
      // First tick: lastFinalized is null, so nothing is finalized.
      now = DateTime.utc(2026, 12, 3, 12);
      rollup.tick('2026-12-03');
      expect(rollup.lastTick!.finalized, isEmpty);
      expect(store.playDaily('2026-12-02', _game), isNull);
    });

    test('a restart resumes from the last finalized day', () {
      receive([ev(_launch, PlayEventKind.launch)]);
      rollup.tick('2026-12-03');
      now = DateTime.utc(2026, 12, 4, 0, 5);
      rollup.tick('2026-12-04');
      expect(rollup.lastTick!.finalized, ['2026-12-03']);
      // A new instance over the same store does not re-finalize.
      final again = PlayRollup(store: store, now: () => now);
      again.tick('2026-12-04');
      expect(again.lastTick!.finalized, isEmpty);
    });

    test('CatalogRollup.tick drives the play rollup on the same boundary', () {
      // A catalog rollup over its own directory and this store. Its tick
      // must rebuild today's play summary without being asked.
      final dir = GameDirectory(
        sqlite3.openInMemory(),
        source: 'http://pds.test',
        now: () => now,
      );
      final catalog = CatalogRollup(
        directory: dir,
        store: store,
        now: () => now,
      );
      addTearDown(dir.db.dispose);

      receive([ev(_launch, PlayEventKind.launch)]);
      receive([ev(_launch, PlayEventKind.play)]);
      catalog.tick();
      expect(catalog.play.lastTick, isNotNull);
      expect(summary(_game)?.plays, 1);

      // The next day: the catalog tick finalizes the closed day.
      now = DateTime.utc(2026, 12, 4, 0, 5);
      catalog.tick();
      expect(catalog.play.lastTick!.finalized, ['2026-12-03']);
      expect(store.playDaily('2026-12-03', _game)!.coverage, AnalyticsCoverage.complete);
    });
  });

  group('PlayEventIngest', () {
    late Database db;
    late GameDirectory directory;
    late AnalyticsStore store;
    late PlayEventIngest ingest;
    late DateTime now;
    final blockedGames = <String>{};
    // A different build CID from the one the listing names.
    const otherCid =
        'bafyreibbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

    Map<String, Object?> listing(String cid) => {
      r'$type': catalogCollection,
      'name': 'Alpha',
      'tagline': 'Alpha, in two minutes.',
      'playUrl': 'https://play.example/alpha',
      'updatedAt': '2026-12-03T09:00:00.000Z',
      'build': {
        'uri': 'at://$_did/gg.devolve.game.build/${'a' * 31}a',
        'cid': cid,
      },
    };

    Future<void> publish(Map<String, Object?> record) => directory.onCommit(
      FirehoseCommit(
        seq: 1,
        repo: _did,
        time: now,
        ops: [
          FirehoseOp(
            action: 'create',
            path: '$catalogCollection/3kzaaaaaaaaaa',
            cid: CID.createFromBytes(
              dagCborEncode(record),
              Multicodec.dagCbor,
            ).toString(),
            record: record,
          ),
        ],
      ),
    );

    Map<String, Object?> event({
      String kind = 'launch',
      String cid = _cid,
      String game = _game,
    }) => {'launch': _launch, 'kind': kind, 'game': game, 'cid': cid};

    PlayIngestResult send(List<Map<String, Object?>> events) => ingest
        .accept(jsonEncode({'v': 1, 'events': events}));

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12);
      blockedGames.clear();
      db = sqlite3.openInMemory();
      directory = GameDirectory(
        db,
        source: 'http://pds.test',
        now: () => now,
        blockedGames: blockedGames,
      );
      store = AnalyticsStore.inMemory(now: () => now);
      ingest = PlayEventIngest(
        store: store,
        isPublishedBuild: directory.isPublishedBuild,
        now: () => now,
      );
    });

    tearDown(() {
      store.close();
      db.dispose();
    });

    test('accepts an event for the listing\'s current build', () async {
      await publish(listing(_cid));
      final result = send([event()]);
      expect(result, (accepted: 1, rejected: 0));
      expect(store.playEventsForDay('2026-12-03'), hasLength(1));
    });

    test('drops an event whose build the catalog no longer names', () async {
      await publish(listing(_cid));
      final result = send([event(cid: otherCid)]);
      expect(result, (accepted: 0, rejected: 1));
      expect(store.playEventsForDay('2026-12-03'), isEmpty);
    });

    test('drops an event for a game that was never published', () async {
      final result = send([event()]);
      expect(result, (accepted: 0, rejected: 1));
    });

    test('drops an event for a game that was unpublished or blocked', () async {
      await publish(listing(_cid));
      directory.purgeBlockedGame(_game);
      expect(send([event()]), (accepted: 0, rejected: 1));
    });

    test('a blocked game configured on the directory is not a published build',
        () async {
      await publish(listing(_cid));
      blockedGames.add(_game);
      expect(directory.isPublishedBuild(_game, _cid), isFalse);
      expect(send([event()]), (accepted: 0, rejected: 1));
    });

    test('filters a stale event but keeps the rest of the batch', () async {
      await publish(listing(_cid));
      final result = send([
        event(),
        event(kind: 'loaded', cid: otherCid),
        event(kind: 'play'),
      ]);
      expect(result, (accepted: 2, rejected: 1));
      expect(store.playEventsForDay('2026-12-03'), hasLength(2));
    });

    test('a replayed batch is accepted as zero new and never double counted',
        () async {
      await publish(listing(_cid));
      expect(send([event()]).accepted, 1);
      expect(send([event()]).accepted, 0);
      expect(store.playEventsForDay('2026-12-03'), hasLength(1));
    });

    test('a malformed body is rejected whole and never throws', () async {
      await publish(listing(_cid));
      expect(ingest.accept('not json'), (accepted: 0, rejected: 1));
      expect(ingest.accept('{"v":1,"events":[]}'), (accepted: 0, rejected: 1));
      expect(
        send([event(), {...event(), 'game': 'https://evil.example'}]),
        (accepted: 0, rejected: 1),
      );
      expect(store.playEventsForDay('2026-12-03'), isEmpty);
    });
  });

  group('per-game analytics query', () {
    const base = {
      'metric': 'plays',
      'from': '2026-12-01',
      'to': '2026-12-04',
    };

    test('a per-game metric requires a well-formed game scope', () {
      final ok = parseAnalyticsQuery({...base, 'game': _game});
      expect(ok.error, isNull);
      expect(ok.metric, AnalyticsMetric.plays);
      expect(ok.game, _game);

      expect(parseAnalyticsQuery(base).error, contains('game must be'));
      expect(
        parseAnalyticsQuery({...base, 'game': 'https://nope'}).error,
        contains('game must be'),
      );
      expect(
        parseAnalyticsQuery({...base, 'game': ''}).error,
        contains('game must be'),
      );
    });

    test('an installation-wide metric refuses a game scope', () {
      final query = parseAnalyticsQuery({
        'metric': 'published_games',
        'from': '2026-12-01',
        'to': '2026-12-04',
        'game': _game,
      });
      expect(query.error, contains('not a valid scope'));
      expect(parseAnalyticsQuery({
        'metric': 'published_games',
        'from': '2026-12-01',
        'to': '2026-12-04',
      }).game, isNull);
    });

    test('every per-game metric is in the allowlist', () {
      for (final m in AnalyticsMetric.values.where((m) => m.isPerGame)) {
        expect(
          parseAnalyticsQuery({...base, 'metric': m.wireValue, 'game': _game}).error,
          isNull,
          reason: m.wireValue,
        );
      }
      expect(AnalyticsMetric.playLoadP95.unit, 'milliseconds');
    });
  });

  group('per-game series', () {
    late AnalyticsStore store;
    late PlayRollup rollup;
    late DateTime now;

    setUp(() {
      now = DateTime.utc(2026, 12, 3, 12);
      store = AnalyticsStore.inMemory(now: () => now);
      rollup = PlayRollup(store: store, now: () => now);
    });

    tearDown(() => store.close());

    test('reads a per-game series and marks absent days unavailable', () {
      final hist = List<int>.filled(AnalyticsStore.loadBucketsMs.length + 1, 0);
      store.writePlayDaily('2026-12-02', (
        game: _game,
        launches: 10,
        loaded: 8,
        plays: 5,
        failed: 1,
        unresolved: 1,
        hist: hist,
        coverage: AnalyticsCoverage.complete,
      ));
      final series = rollup.series(
        AnalyticsMetric.plays,
        _game,
        '2026-12-01',
        '2026-12-04',
      );
      expect(series.source, 'browser');
      expect(series.game, _game);
      expect(series.points.map((p) => p.value), [null, 5, null]);
      expect(series.points.map((p) => p.coverage), [
        AnalyticsCoverage.unavailable,
        AnalyticsCoverage.complete,
        AnalyticsCoverage.unavailable,
      ]);
    });

    test('percentile is read from the histogram, and null with no samples', () {
      final hist = List<int>.filled(AnalyticsStore.loadBucketsMs.length + 1, 0);
      // 19 samples at <=500ms, 1 at <=2000ms: p95 is 500, p99 would be 2000.
      hist[1] = 19;
      hist[3] = 1;
      store.writePlayDaily('2026-12-03', (
        game: _game,
        launches: 20,
        loaded: 20,
        plays: 20,
        failed: 0,
        unresolved: 0,
        hist: hist,
        coverage: AnalyticsCoverage.complete,
      ));
      expect(PlayRollup.percentile(hist, 0.95), 500);
      expect(PlayRollup.percentile(hist, 0.99), 2000);
      expect(
        rollup.series(AnalyticsMetric.playLoadP95, _game, '2026-12-03', '2026-12-04')
            .points
            .single
            .value,
        500,
      );
      // A day with a summary but no load samples: null, not zero.
      store.writePlayDaily('2026-12-02', (
        game: _game,
        launches: 3,
        loaded: 0,
        plays: 0,
        failed: 3,
        unresolved: 0,
        hist: List<int>.filled(AnalyticsStore.loadBucketsMs.length + 1, 0),
        coverage: AnalyticsCoverage.complete,
      ));
      expect(
        rollup.series(AnalyticsMetric.playLoadP95, _game, '2026-12-02', '2026-12-03')
            .points
            .single
            .value,
        isNull,
      );
    });

    test('the JSON carries scope=game and the game URI', () {
      final series = rollup.series(
        AnalyticsMetric.launches,
        _game,
        '2026-12-03',
        '2026-12-04',
      );
      final json = analyticsSeriesJson(series);
      expect(json['scope'], 'game');
      expect(json['game'], _game);
      expect(json['metric'], 'launches');
      expect(json['points'], [
        {'start': '2026-12-03T00:00:00.000Z', 'value': null, 'coverage': 'unavailable'},
      ]);
    });
  });
}
