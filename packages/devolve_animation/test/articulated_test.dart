import 'dart:math' as math;
import 'package:devolve_animation/design.dart';
import 'package:test/test.dart';

void main() {
  final rig = AnimationRig.fromJson({
    'nodes': [
      {
        'id': 'pivot',
        'parent': 'actor',
        'position': [1, 0, 0],
        'joint': true,
        'material': 'steel',
      },
      {
        'id': 'tip',
        'parent': 'pivot',
        'position': [1, 0, 0],
        'socket': true,
      },
    ],
    'sounds': ['click'],
    'animations': [
      {
        'id': 'fold',
        'channels': [
          {
            'target': 'pivot',
            'path': 'rotation',
            'times': [0, 500],
            'values': [
              [0, 0, 0, 1],
              [0, 0, 1, 0],
            ],
          },
        ],
      },
    ],
  });
  final bindings = {
    'actor': AnimationBinding(
      start: [2, 0, 0],
      end: [2, 0, -2],
      scale: [2, 1, 1],
    ),
    'beacon': AnimationBinding(start: [0, 3, 0], end: [0, 3, 0]),
  };
  Json doc() => {
    'id': 'action',
    'format': 'devolve.animation',
    'version': 2,
    'durationMs': 1000,
    'tracks': [
      {
        'id': 'swivel',
        'target': 'pivot',
        'channel': 'rotation',
        'keys': [
          {
            'id': 'k0',
            't': 0,
            'value': [0, 0, 0, 1],
            'ease': [.25, 0, .75, 1],
          },
          {
            'id': 'k1',
            't': 500,
            'value': [0, 0, 1, 0],
          },
        ],
      },
      {
        'id': 'hide',
        'target': 'pivot',
        'channel': 'visible',
        'keys': [
          {'id': 'v0', 't': 0, 'value': true},
          {'id': 'v1', 't': 800, 'value': false},
        ],
      },
      {
        'id': 'fade',
        'target': 'pivot',
        'channel': 'material.opacity',
        'keys': [
          {'id': 'f0', 't': 0, 'value': 1},
          {'id': 'f1', 't': 500, 'value': 0},
        ],
      },
    ],
    'events': [
      {
        'id': 'burst',
        'kind': 'effect',
        'ref': 'pulse',
        'target': 'tip',
        'destination': 'beacon',
        'optional': true,
        't': 200,
        'durationMs': 500,
        'seed': 7,
      },
      {
        'id': 'snap',
        'kind': 'audio',
        'ref': 'click',
        'target': 'pivot',
        'optional': true,
        't': 200,
        'gain': .5,
      },
      {'id': 'hit', 'kind': 'marker', 'name': 'impact', 't': 200},
    ],
  };
  AnimationClip compile(Json data) =>
      AnimationClip.compile(data, bindings, rig: rig, effects: {'pulse'});
  test(
    'Z hinge under scaled root drives world socket, material, silent intervals and audio',
    () {
      final clip = compile(doc());
      final frame = clip.sampleFrame(250);
      final e = frame['activeEffects'].single;
      expect(e['origin'][0], closeTo(4, 1e-6));
      expect(e['origin'][1], closeTo(1, 1e-6));
      expect(e['destination'], [0, 3, 0]);
      expect(e['ageMs'], 50);
      expect(frame['poses']['pivot']['opacity'], .5);
      expect(clip.sample(799)['pivot']!.visible, true);
      expect(clip.sample(800)['pivot']!.visible, false);
      expect(clip.start().advance(850)['events'], hasLength(2));
      final p = clip.start(audio: true);
      expect((p.advance(600)['events'] as List).map((e) => e['id']), [
        'burst',
        'snap',
        'hit',
      ]);
      expect(p.seek(250)['events'], isEmpty);
      expect(p.advance(700)['activeEffects'], isEmpty);
      expect(p.seek(200)['activeEffects'].single['ageMs'], 0);
      expect(p.advance(201)['events'], isEmpty);
      expect(clip.sampleFrame(250), frame);
    },
  );
  test('short arc and normalized output near antipodes', () {
    final d = doc();
    d['tracks'][0]['keys'][1]['value'] = [0, 0, -math.sqrt1_2, -math.sqrt1_2];
    final q = compile(d).sample(250)['pivot']!.rotation!;
    expect(q[2], closeTo(math.sin(math.pi / 8), 1e-6));
    expect(q[3], closeTo(math.cos(math.pi / 8), 1e-6));
  });
  test(
    'reject non-opt-in clients, conflicting writers, invalid curves and unknown sockets',
    () {
      expect(
        () => AnimationClip.compile(doc(), bindings),
        throwsA(isA<AnimationProblem>()),
      );
      for (final mutate in <void Function(Json)>[
        (d) => d['tracks'][0]['target'] = 'tip',
        (d) => d['tracks'][0]['keys'][0]['value'] = [0, 0, 0, 0],
        (d) => d['tracks'][0]['keys'][0]['ease'] = [.7, 0, .2, 1],
        (d) => d['tracks'].add({
          'id': 'x',
          'channel': 'spin',
          'target': 'pivot',
          'keys': [
            {'id': 'z', 't': 0, 'value': 90},
          ],
        }),
        (d) => d['native'] = {'ref': 'fold', 't': 0},
        (d) => d['events'][0]['durationMs'] = 900,
        (d) => d['events'][1]['gain'] = 1.1,
        (d) => d['tracks'][2]['channel'] = 'path.lift',
      ]) {
        final changed = doc();
        mutate(changed);
        expect(() => compile(changed), throwsA(isA<AnimationProblem>()));
      }
      final broken = doc();
      broken['events'][0]['target'] = 'missing';
      final clip = compile(broken);
      expect(clip.warnings, hasLength(1));
      expect(clip.sampleFrame(300)['activeEffects'], isEmpty);
      expect(clip.eventsBetween(0, 900).single['id'], 'hit');
      expect(
        () => AnimationRig.fromJson({
          'nodes': [
            {'id': 'x', 'parent': 'y'},
            {'id': 'y', 'parent': 'x'},
          ],
        }),
        throwsA(isA<AnimationProblem>()),
      );
    },
  );
  test(
    'shared draft imports by absolute time and exposes socket metadata without pixels',
    () async {
      final d = AnimationDraft(
        session: 'rig-1',
        slot: 'open',
        baseline: doc(),
        bindings: bindings,
        rig: rig,
        effects: {'pulse'},
      );
      final tools = animationDesignTools(
        () => d,
        active: () => true,
        preview: (_, _) {},
      );
      Future<Json> call(String name, Json args) async =>
          await tools
                  .singleWhere((t) => t.name == 'animation_$name')
                  .handler(args)
              as Json;
      expect((await call('scene', {}))['sockets'], ['tip']);
      expect(
        (await call('patch', {
          'session': d.session,
          'slot': d.slot,
          'expectedRevision': 0,
          'requestId': 'a',
          'operations': [
            {'op': 'removeTrack', 'track': 'swivel'},
            {
              'op': 'setNative',
              'native': {'ref': 'fold', 't': 100},
            },
          ],
        }))['revision'],
        1,
      );
      final sample = await call('sample', {
        'targets': ['tip'],
        'times': [350],
      });
      expect(sample['rows'].single[3], closeTo(1, 1e-6));
      expect(sample['activeEffects'].single['ageMs'], 150);
      expect(d.clip.sample(50)['pivot']!.rotation, [0, 0, 0, 1]);
      expect(d.clip.sample(900)['pivot']!.rotation, [0, 0, 1, 0]);
      d.edit([
        {'op': 'retime', 'durationMs': 500},
      ]);
      expect(d.document['events'][0]['durationMs'], 250);
      expect(d.document['native']['t'], 50);
      expect(d.undo()['revision'], 3);
    },
  );
  test('large scene discovery pages nodes and samples named joints', () async {
    final large = AnimationRig.fromJson({
      'nodes': [
        for (var i = 0; i < 40; i++)
          {'id': 'part$i', 'parent': 'actor', 'joint': true},
      ],
    });
    final draft = AnimationDraft(
      session: 'test',
      slot: 'demo',
      baseline: doc()..['tracks'] = [],
      bindings: bindings,
      rig: large,
    );
    final tools = animationDesignTools(
      () => draft,
      active: () => true,
      preview: (_, _) {},
    );
    Future<Json> call(String name, Json args) async =>
        await tools
                .singleWhere((t) => t.name == 'animation_$name')
                .handler(args)
            as Json;
    final page = await call('scene', {});
    expect(page['nodes'], hasLength(32));
    final last = await call('scene', {'offset': page['nextOffset']});
    expect(last['nodes'], hasLength(8));
    expect(last.containsKey('nextOffset'), false);
    expect(
      (await call('sample', {
        'targets': ['part37'],
        'times': [0],
      }))['rows'].single[1],
      'part37',
    );
    expect(
      (await call('sample', {
        'targets': ['part37', 'part37'],
      }))['code'],
      'invalid_targets',
    );
  });
}
