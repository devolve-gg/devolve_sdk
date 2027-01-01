import 'dart:convert';
import 'dart:io';
import 'package:devolve_animation/devolve_animation.dart';

void main() {
  final fixture = File(
    'lib/src/spec/launch-strike.json',
  ).readAsStringSync();
  final bindings = {
    for (var i = 0; i < 16; i++)
      i == 0 ? 'actor' : 'actor$i': AnimationBinding(
        start: [0, 0, 0],
        end: [0, 0, -2],
      ),
  };
  final doc = jsonDecode(fixture);
  final source = doc['tracks'] as List;
  doc['tracks'] = [
    for (final actor in bindings.keys)
      for (final t in source)
        {
          ...t as Json,
          'id': '$actor.${t['id']}',
          'target': actor,
          'keys': [
            for (final key in t['keys'])
              {...key as Json, 'id': '$actor.${key['id']}'},
          ],
        },
  ];
  final clip = AnimationClip.compile(doc, bindings, effects: {'landing-dust'});
  final watch = Stopwatch();
  final durations = <int>[];
  double sum = 0;
  for (var i = 0; i < 1100; i++) {
    final t = i % 1000.0;
    watch
      ..reset()
      ..start();
    for (final offset in [0, 100]) {
      final poses = clip.sample(t + offset);
      for (final p in poses.values) {
        sum += p.position[2];
      }
    }
    sum += clip.eventsBetween(t - 16, t).length;
    watch.stop();
    if (i >= 100) durations.add(watch.elapsedMicroseconds);
  }
  durations.sort();
  print(
    '32 targets, two samples + cues p95 ${durations[949]} us, checksum $sum',
  );
}
