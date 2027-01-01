/// The game shell's play report: what to send and when.
///
/// Pure, so it is tested on the VM with a fake clock and a recording
/// transport. The DOM adapter in `web/player.dart` feeds it events and
/// gives it a `post`; nothing here touches the page.
///
/// The contract with the collector is `decodePlayBatch` on the AppView
/// side. This class produces exactly that shape and nothing else: a
/// random launch ID per page load, the game URI and build CID the
/// gateway verified when it served the page, an event from a fixed list,
/// and bounded durations. There is no field for who is playing.
///
/// Nothing here may ever block play: every failure is swallowed, and the
/// queue is bounded so a collector that never answers cannot grow memory.
library;

import 'dart:math';

/// What one report says. Mirrors the collector's allowlist.
enum PlayStage {
  launch('launch'),
  loaded('loaded'),
  play('play'),
  failed('failed');

  const PlayStage(this.wireValue);
  final String wireValue;
}

/// Why a launch failed. Mirrors the collector's allowlist.
enum PlayFailureKind {
  entryStatus('entry_status'),
  entryFetch('entry_fetch'),
  shellSetup('shell_setup');

  const PlayFailureKind(this.wireValue);
  final String wireValue;
}

/// How the telemetry talks to the network and the clock. Injected.
typedef PlayTransport = ({
  /// Sends one JSON body. Must never throw into the caller; the shell's
  /// adapter uses fire-and-forget and `sendBeacon` on page hide.
  void Function(String body) post,

  /// The wall clock, in milliseconds since the page's time origin, for
  /// durations. Not used for anything the collector trusts.
  int Function() nowMs,
});

/// Visible time a loaded frame needs before it counts as a play.
const kPlayVisibleMs = 10 * 1000;

/// How often queued events are sent when the queue has not filled.
const kPlayFlushMs = 5 * 1000;

/// A 128-bit random ID as 32 lowercase hex characters. The only
/// identifier in a report, and it lives for one page load.
String newLaunchId(Random random) {
  final hex = StringBuffer();
  for (var i = 0; i < 16; i++) {
    hex.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return hex.toString();
}

final class PlayTelemetry {
  PlayTelemetry({
    required this.launch,
    required this.game,
    required this.cid,
    required PlayTransport transport,
    this.flushIntervalMs = kPlayFlushMs,
    this.flushAtEvents = 20,
    this.playVisibleMs = kPlayVisibleMs,
    this.maxQueue = 100,
    Object? Function(void Function(), int)? schedule,
    void Function(Object?)? cancel,
  }) : _post = transport.post,
       _nowMs = transport.nowMs,
       _schedule = schedule ?? _defaultSchedule,
       _cancel = cancel ?? _defaultCancel;

  final String launch;
  final String game;
  final String cid;
  final int flushIntervalMs;
  final int flushAtEvents;
  final int playVisibleMs;
  final int maxQueue;

  final void Function(String body) _post;
  final int Function() _nowMs;
  final Object? Function(void Function(), int) _schedule;
  final void Function(Object?) _cancel;

  final _queue = <Map<String, Object?>>[];
  final _sent = <PlayStage>{};
  Object? _timer;
  bool _started = false;
  bool _finished = false;
  int? _visibleSince;
  int _visibleMs = 0;

  bool get sentLaunch => _sent.contains(PlayStage.launch);
  bool get sentLoaded => _sent.contains(PlayStage.loaded);
  bool get sentPlay => _sent.contains(PlayStage.play);
  bool get sentFailed => _sent.contains(PlayStage.failed);
  bool get isFinished => _finished;
  int get queued => _queue.length;

  /// First visible mount. Starts the clock for load time.
  void start() {
    if (_started) return;
    _started = true;
    _enqueue({'kind': PlayStage.launch.wireValue});
    _arm();
  }

  /// The entry page was fetched and the game frame loaded. [entryMs] is
  /// the entry fetch, [loadMs] the navigation start to frame load.
  void loaded({required int entryMs, required int loadMs}) {
    if (!_started || _finished || sentLoaded || sentFailed) return;
    _enqueue({
      'kind': PlayStage.loaded.wireValue,
      'entryMs': entryMs,
      'loadMs': loadMs,
    });
  }

  /// Entry fetch or shell setup failed. Terminal.
  void failed(PlayFailureKind kind, {int? entryMs}) {
    if (!_started || _finished || sentFailed || sentLoaded) return;
    _enqueue({
      'kind': PlayStage.failed.wireValue,
      'failure': kind.wireValue,
      'entryMs': ?entryMs,
    });
    _finish();
  }

  /// The page became visible.
  void visible() {
    if (_finished || _visibleSince != null) return;
    _visibleSince = _nowMs();
  }

  /// The page was hidden. Accumulates the visible interval; a play is
  /// counted once ten seconds have accumulated with the page visible.
  void hidden() {
    final since = _visibleSince;
    if (since == null) return;
    _visibleSince = null;
    _accumulate(_nowMs() - since);
  }

  /// The page is going away: flush what is queued, best effort.
  void pageHide() {
    hidden();
    flush();
    _cancel(_timer);
    _timer = null;
  }

  /// Sends everything queued now.
  void flush() {
    if (_queue.isEmpty) return;
    final body = _body(_queue.toList());
    _queue.clear();
    try {
      _post(body);
    } catch (_) {
      // A blocked collector never prevents play, and a lost report is
      // worth nothing compared to a lost frame.
    }
  }

  void _accumulate(int delta) {
    if (delta <= 0) return;
    _visibleMs += delta;
    if (_visibleMs >= playVisibleMs && !sentPlay) {
      _enqueue({'kind': PlayStage.play.wireValue});
      _finish();
    }
  }

  /// Visible time is also checked on a tick, so a page that stays
  /// visible (never hidden) still counts its play without a visibility
  /// change to trigger it.
  void tick() {
    if (_finished) return;
    final since = _visibleSince;
    if (since != null) _accumulate(_nowMs() - since);
    flush();
    if (!_finished) _arm();
  }

  void _enqueue(Map<String, Object?> event) {
    final stage = PlayStage.values.firstWhere(
      (s) => s.wireValue == event['kind'],
    );
    _sent.add(stage);
    if (_queue.length >= maxQueue) _queue.removeAt(0);
    _queue.add(event);
    if (_queue.length >= flushAtEvents) flush();
  }

  String _body(List<Map<String, Object?>> events) {
    final out = StringBuffer('{"v":1,"events":[');
    var first = true;
    for (final e in events) {
      if (!first) out.write(',');
      first = false;
      out
        ..write('{"launch":"$launch","game":')
        ..write(_jsonString(game))
        ..write(',"cid":"$cid","kind":"${e['kind']}"');
      for (final key in ['entryMs', 'loadMs']) {
        final v = e[key];
        if (v is int) out.write(',"$key":$v');
      }
      final failure = e['failure'];
      if (failure is String) out.write(',"failure":"$failure"');
      out.write('}');
    }
    out.write(']}');
    return out.toString();
  }

  void _arm() {
    _cancel(_timer);
    late final void Function() fire;
    fire = () {
      _timer = null;
      tick();
    };
    _timer = _schedule(fire, flushIntervalMs);
  }

  void _finish() {
    if (_finished) return;
    _finished = true;
    _cancel(_timer);
    _timer = null;
    flush();
  }

  static String _jsonString(String s) {
    final out = StringBuffer('"');
    for (final unit in s.runes) {
      switch (unit) {
        case 0x22:
          out.write(r'\"');
        case 0x5C:
          out.write(r'\\');
        case 0x0A:
          out.write(r'\n');
        case 0x0D:
          out.write(r'\r');
        case 0x09:
          out.write(r'\t');
        case _ when unit < 0x20:
          out.write('\\u${unit.toRadixString(16).padLeft(4, '0')}');
        default:
          out.writeCharCode(unit);
      }
    }
    return '${out.toString()}"';
  }

  static Object? _defaultSchedule(void Function() fn, int ms) {
    var cancelled = false;
    Future.delayed(Duration(milliseconds: ms), () {
      if (!cancelled) fn();
    });
    return () => cancelled = true;
  }

  static void _defaultCancel(Object? timer) {
    if (timer is void Function()) timer();
  }
}

/// The shape the adapter in `web/player.dart` hands to [PlayTelemetry]:
/// the game URI and build CID the gateway verified for this page.
typedef PlayPage = ({String game, String cid});
