// The shell's play report, with a fake clock and a recording transport so
// every timing path is deterministic. The contract under test is
// decodePlayBatch on the AppView side; these bodies must be what it accepts.
import 'dart:convert';
import 'dart:math';

import 'package:devolve_game_cdn/play_telemetry.dart';
import 'package:test/test.dart';

const _game =
    'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/gg.devolve.game.catalog/3kzaaaaaaaaaa';
const _cid =
    'bafyreiaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _launch = '0123456789abcdef0123456789abcdef';

/// A manually advanced clock and scheduler.
class _Clock {
  int ms = 0;
  final _pending = <int, void Function()>{};
  final _fires = <int, int>{};
  var _nextId = 0;
  final sent = <String>[];

  int now() => ms;

  Object? schedule(void Function() fn, int delay) {
    final id = _nextId++;
    _pending[id] = fn;
    _fires[id] = ms + delay;
    return id;
  }

  void cancel(Object? timer) {
    if (timer is int) {
      _pending.remove(timer);
      _fires.remove(timer);
    }
  }

  /// Advances to `ms + delta`, firing timers in scheduled order.
  void advance(int delta) {
    final target = ms + delta;
    while (true) {
      int? next;
      for (final entry in _fires.entries) {
        if (entry.value <= target &&
            (next == null || entry.value < _fires[next]!)) {
          next = entry.key;
        }
      }
      if (next == null) break;
      ms = _fires.remove(next)!;
      _pending.remove(next)?.call();
    }
    ms = target;
  }

  PlayTransport transport() => (
    post: (body) => sent.add(body),
    nowMs: now,
  );

  List<Map<String, dynamic>> events() => [
    for (final body in sent)
      for (final e in (jsonDecode(body) as Map)['events'] as List)
        e as Map<String, dynamic>,
  ];
}

PlayTelemetry _telemetry(_Clock clock, {int playVisibleMs = 10000}) =>
    PlayTelemetry(
      launch: _launch,
      game: _game,
      cid: _cid,
      transport: clock.transport(),
      playVisibleMs: playVisibleMs,
      schedule: clock.schedule,
      cancel: clock.cancel,
    );

void main() {
  group('newLaunchId', () {
    test('is 32 lowercase hex characters', () {
      final id = newLaunchId(Random(1));
      expect(id, hasLength(32));
      expect(id, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(newLaunchId(Random(1)), isNot(newLaunchId(Random(2))));
    });
  });

  group('PlayTelemetry', () {
    late _Clock clock;

    setUp(() => clock = _Clock());

    test('a full session reports launch, loaded, play in order', () {
      final t = _telemetry(clock);
      t.start();
      expect(clock.sent, isEmpty); // queued, not yet flushed
      t.loaded(entryMs: 120, loadMs: 800);
      t.visible();
      clock.advance(5000); // flush tick
      t.hidden();
      t.visible();
      clock.advance(5000); // 10s accumulated
      final events = clock.events();
      expect(events.map((e) => e['kind']), ['launch', 'loaded', 'play']);
      for (final e in events) {
        expect(e['launch'], _launch);
        expect(e['game'], _game);
        expect(e['cid'], _cid);
      }
      expect(events[1]['entryMs'], 120);
      expect(events[1]['loadMs'], 800);
      expect(t.isFinished, isTrue);
    });

    test('a page that is never hidden still counts its play', () {
      final t = _telemetry(clock);
      t.start();
      t.loaded(entryMs: 0, loadMs: 100);
      t.visible();
      clock.advance(10000);
      expect(clock.events().map((e) => e['kind']), contains('play'));
    });

    test('hidden time does not count toward a play', () {
      final t = _telemetry(clock);
      t.start();
      t.loaded(entryMs: 0, loadMs: 100);
      t.visible();
      clock.advance(4000);
      t.hidden();
      clock.advance(60000); // hidden for a minute
      t.visible();
      clock.advance(4000); // 8s visible total
      expect(clock.events().map((e) => e['kind']), isNot(contains('play')));
      clock.advance(2000);
      expect(clock.events().map((e) => e['kind']), contains('play'));
    });

    test('a loaded frame with no entry timing still reports loaded', () {
      final t = _telemetry(clock);
      t.start();
      t.loaded(entryMs: 0, loadMs: 0);
      clock.advance(5000);
      final loaded = clock.events().singleWhere((e) => e['kind'] == 'loaded');
      expect(loaded['loadMs'], 0);
    });

    test('a failed launch is terminal and reports its category', () {
      final t = _telemetry(clock);
      t.start();
      t.failed(PlayFailureKind.entryStatus, entryMs: 300);
      expect(t.isFinished, isTrue);
      // Nothing after a failure is reported.
      t.loaded(entryMs: 1, loadMs: 1);
      t.visible();
      clock.advance(60000);
      final events = clock.events();
      expect(events.map((e) => e['kind']), ['launch', 'failed']);
      expect(events[1]['failure'], 'entry_status');
      expect(events[1]['entryMs'], 300);
    });

    test('pageHide flushes what is queued, best effort', () {
      final t = _telemetry(clock);
      t.start();
      t.loaded(entryMs: 10, loadMs: 20);
      expect(clock.sent, isEmpty);
      t.pageHide();
      expect(clock.events().map((e) => e['kind']), ['launch', 'loaded']);
    });

    test('a transport that throws never surfaces into the caller', () {
      final t = PlayTelemetry(
        launch: _launch,
        game: _game,
        cid: _cid,
        transport: (
          post: (_) => throw StateError('blocked'),
          nowMs: clock.now,
        ),
        schedule: clock.schedule,
        cancel: clock.cancel,
      );
      t.start();
      expect(t.flush, returnsNormally);
      expect(t.isFinished, isFalse);
    });

    test('the queue is bounded so a dead collector cannot grow memory', () {
      final t = PlayTelemetry(
        launch: _launch,
        game: _game,
        cid: _cid,
        transport: clock.transport(),
        flushAtEvents: 1000,
        maxQueue: 3,
        schedule: clock.schedule,
        cancel: clock.cancel,
      );
      t.start();
      t.loaded(entryMs: 1, loadMs: 1);
      t.visible();
      clock.advance(10000);
      // Only three stages exist; the bound itself is what matters, so
      // drive it with a lower maxQueue than the session produces.
      expect(t.queued, lessThanOrEqualTo(3));
    });

    test('each event is reported once', () {
      final t = _telemetry(clock);
      t.start();
      t.loaded(entryMs: 1, loadMs: 1);
      t.loaded(entryMs: 2, loadMs: 2);
      t.visible();
      clock.advance(10000);
      final kinds = clock.events().map((e) => e['kind']).toList();
      expect(kinds.where((k) => k == 'launch'), hasLength(1));
      expect(kinds.where((k) => k == 'loaded'), hasLength(1));
      expect(kinds.where((k) => k == 'play'), hasLength(1));
    });

    test('a game URI with a quote is escaped, not injected', () {
      final t = PlayTelemetry(
        launch: _launch,
        game: 'at://x/"y',
        cid: _cid,
        transport: clock.transport(),
        schedule: clock.schedule,
        cancel: clock.cancel,
      );
      t.start();
      t.pageHide();
      final decoded = jsonDecode(clock.sent.single) as Map;
      expect((decoded['events'] as List).single['game'], 'at://x/"y');
    });
  });
}
