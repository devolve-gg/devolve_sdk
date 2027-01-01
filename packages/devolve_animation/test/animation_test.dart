import 'dart:convert';
import 'dart:io';
import 'package:devolve_animation/devolve_animation.dart';
import 'package:test/test.dart';

Json fixture(String name) =>
    jsonDecode(File('lib/src/spec/$name.json').readAsStringSync());
final bindings = {
  'actor': AnimationBinding(start: [0, 0, 0], end: [0, 0, -2]),
};
AnimationClip compile(Json d) =>
    AnimationClip.compile(d, bindings, effects: {'landing-dust'});

void main() {
  final vectors = fixture('vectors');
  test('portable vectors and immutable snapshot', () {
    final d = fixture('launch-strike'), clip = compile(d);
    d['tracks'].clear();
    for (final row in vectors['samples']) {
      final p = clip.sample(row[0].toDouble())['actor']!;
      for (var i = 0; i < 3; i++) {
        expect(p.position[i], closeTo(row[i + 1], 1e-6));
      }
      expect(p.scale, [1, 1, 1]);
    }
    expect(
      clip.eventsBetween(550, 850).map((e) => [e['id'], e['t']]),
      vectors['events'],
    );
    expect(clip.eventsBetween(600, 850), isEmpty);
    expect(() => clip.sample(double.nan), throwsA(isA<AnimationProblem>()));
  });
  test('malformed values, target resolution and budgets', () {
    for (final invalid in vectors['invalid']) {
      dynamic d = fixture('launch-strike'), node = d;
      final path = invalid['path'].split('.') as List<String>;
      for (final part in path.take(path.length - 1)) {
        node = node[int.tryParse(part) ?? part];
      }
      node[path.last] = invalid['value'];
      expect(
        () => compile(d),
        throwsA(isA<AnimationProblem>()),
        reason: invalid.toString(),
      );
    }
    final doc = fixture('launch-strike');
    for (final limits in [
      const AnimationLimits(bytes: 32),
      const AnimationLimits(keys: 5),
      const AnimationLimits(durationMs: 999),
    ]) {
      expect(
        AnimationClip.validate(doc, bindings, limits: limits).single['code'],
        'invalid_document',
      );
    }
    final fallback = AnimationClip.compile(doc, bindings);
    expect(fallback.warnings.single, contains('landing-dust'));
    expect(fallback.eventsBetween(-1, 1000).single['id'], 'hit');
    doc['tracks'][0]['keys'][0]['value'] = double.infinity;
    expect(() => compile(doc), throwsA(isA<AnimationProblem>()));
  });
  test('step, coincident facing, scale and unwrapped angles', () {
    final doc = fixture('launch-strike')
      ..['tracks'] = [
        for (final ch in ['path.side', 'spin', 'scale'])
          {
            'id': ch,
            'target': 'actor',
            'channel': ch,
            'keys': [
              {
                'id': '${ch}A',
                't': 0,
                'value': ch == 'scale' ? [1, 2, 3] : 0,
                'ease': 'step',
              },
              {
                'id': '${ch}B',
                't': 500,
                'value': ch == 'scale'
                    ? [2, 3, 4]
                    : ch == 'spin'
                    ? 720
                    : 1,
              },
            ],
          },
      ];
    final clip = AnimationClip.compile(doc, {
      'actor': AnimationBinding(
        start: [0, 0, 0],
        end: [0, 0, 0],
        unit: 2,
        facing: [1, 0, 0],
        scale: [2, 1, 3],
      ),
    });
    expect(clip.sample(499.9)['actor']!.spin, 0);
    final p = clip.sample(500)['actor']!;
    expect(p.position, [0, 0, 2]);
    expect(p.scale, [4, 3, 12]);
    expect(p.spin, 720);
  });
  for (final hz in [30, 60, 120]) {
    test('independent playback, skip, seek, stop at $hz Hz', () {
      final doc = fixture('launch-strike');
      doc['events'].addAll([
        for (final t in [0, 1000])
          {'id': 'm$t', 't': t, 'kind': 'marker', 'name': 'boundary'},
      ]);
      final clip = compile(doc), one = clip.start(), two = clip.start();
      final delivered = [
        for (var i = 0; i <= hz; i++)
          ...one.advance(i * 1000 / hz)['events'] as List,
      ];
      expect(delivered.map((e) => e['id']), ['m0', 'hit', 'dust', 'm1000']);
      expect(one.advance(1000)['events'], isEmpty);
      expect(two.advance(550)['events'], hasLength(1));
      expect(two.advance(850)['events'], hasLength(2));
      expect(one.seek(600)['events'], isEmpty);
      expect(one.advance(900)['events'], isEmpty);
      one.dispose();
      expect(() => one.seek(0), throwsStateError);
      expect(two.advance(1000)['events'], hasLength(1));
    });
  }
}
