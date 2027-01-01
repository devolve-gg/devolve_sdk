import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:devolve_animation/design.dart';
import 'package:devolve_core/devolve_core.dart' show DesignModeController;
import 'package:test/test.dart';
import 'animation_test.dart' show fixture, bindings;

void main() {
  late AnimationDraft d;
  AnimationDraft open([Json? document]) => AnimationDraft(
    session: 'sample',
    slot: 'demo',
    baseline: fixture('launch-strike'),
    bindings: bindings,
    document: document,
  );
  setUp(() {
    d = open();
  });
  final raise = {
    'op': 'setKeyValue',
    'track': 'jump',
    'key': 'j1',
    'value': 1.5,
  };
  test('batches roll back on a malformed second command or final document', () {
    for (final op in [
      {'op': 'deleteKey', 'track': 'jump', 'key': 'absent'},
      {'op': 'moveKey', 'track': 'jump', 'key': 'j1', 't': 600},
      {'op': 'setKeyValue', 'track': 'jump', 'key': 'j1', 'value': '1'},
      {'op': 'retime', 'durationMs': -1},
    ]) {
      expect(d.edit([raise, op])['operation'], 1);
      expect(d.revision, 0);
      expect(d.dirty, false);
      expect(d.document, d.baseline);
    }
    expect(d.undo()['code'], 'history_unavailable');
  });
  test('validation and templates never change content before acceptance', () {
    expect(d.validate([raise])['valid'], true);
    for (final name in ['leap', 'dash', 'recoil']) {
      final p = d.propose(name, 'actor');
      expect(d.dirty, false);
      expect(d.edit(List<Json>.from(p['operations']))['code'], isNull);
      expect(d.diff(), isNotEmpty);
      d.undo();
    }
    expect(d.revision, 6);
    expect(d.document, d.baseline);
  });
  test('a saved checkpoint persists independently of reset and history', () {
    d.edit([raise]);
    d.markSaved();
    final saved = d.document;
    d.edit([
      {'op': 'reset'},
    ]);
    expect(d.dirty, true);
    d.undo();
    expect(d.dirty, false);
    for (var i = 0; i < 100; i++) {
      d.close();
      expect(d.edit([raise])['code'], 'session_expired');
      d = open(saved);
      expect(d.clip.sample(300)['actor']!.position[1], 1.5);
      d.edit([
        {'op': 'rename', 'id': 'iteration$i'},
      ]);
    }
  });
  test(
    'closed, superseded or edited captures cannot return stale pixels',
    () async {
      for (final action in [
        'close',
        'edit',
        'switch',
        'disconnect',
        'oversize',
      ]) {
        d = open();
        final completer = Completer<Uint8List>();
        var active = true;
        final tools = animationDesignTools(
          () => d,
          active: () => active,
          preview: (_, _) {},
          storyboard: (_) => completer.future,
        );
        final capture = tools.singleWhere(
          (t) => t.name == 'animation_storyboard',
        );
        final pending = capture.handler({});
        switch (action) {
          case 'close':
            d.close();
          case 'edit':
            d.edit([raise]);
          case 'switch':
            d = open();
          case 'disconnect':
            active = false;
        }
        completer.complete(Uint8List(131073));
        expect(
          (await pending as Json)['code'],
          action == 'oversize' ? 'image_too_large' : 'capture_cancelled',
        );
      }
    },
  );
  test('events only hold rest values and expose no foreign objects', () {
    final doc = d.document..['tracks'] = [];
    final clip = AnimationClip.compile(doc, bindings);
    expect(clip.sample(800)['actor']!.position, [0, 0, 0]);
    expect(
      () => clip.eventsBetween(0, 600).first.clear(),
      throwsUnsupportedError,
    );
    expect(
      () => AnimationClip.parse('{', bindings),
      throwsA(isA<AnimationProblem>()),
    );
    expect(
      () => AnimationClip.parse(
        jsonEncode(doc),
        bindings,
        limits: const AnimationLimits(bytes: 3),
      ),
      throwsA(isA<AnimationProblem>()),
    );
  });
  test('combined animation tools reject duplicate names before pairing', () {
    final tools = animationDesignTools(
      () => null,
      active: () => false,
      preview: (_, _) {},
    );
    final mode = DesignModeController(
      label: 'Workshop',
      relayOrigin: Uri.https('play.example.com'),
      tools: [...tools, tools.first],
    );
    expect(mode.buildAgentTools, throwsArgumentError);
  });
}
