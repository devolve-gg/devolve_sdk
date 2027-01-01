import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:devolve_animation/devolve_animation.dart';
import 'package:test/test.dart';
import 'animation_test.dart' show fixture;

void main() {
  final source = File('lib/src/spec/gripper.glb').readAsBytesSync();
  final jsonLength = ByteData.sublistView(source).getUint32(12, Endian.little);
  final original =
      jsonDecode(utf8.decode(source.sublist(20, 20 + jsonLength))) as Json;
  final binOffset = jsonLength + 28;
  Uint8List change(void Function(Json) mutate) {
    final doc = jsonDecode(jsonEncode(original)) as Json;
    mutate(doc);
    final json = utf8.encode(jsonEncode(doc));
    final size = (json.length + 3) & ~3;
    final result = Uint8List.fromList([
      ...source.take(20),
      ...json,
      ...List.filled(size - json.length, 32),
      ...source.skip(binOffset - 8),
    ]);
    ByteData.sublistView(result)
      ..setUint32(8, result.length, Endian.little)
      ..setUint32(12, size, Endian.little);
    return result;
  }

  AnimationRig read(Uint8List data) => AnimationRig.fromGlb(
    data,
    root: 'actor',
    sockets: {'outlet'},
    sounds: {'click'},
    materials: {'alloy'},
  );
  test('GLB native clip, world pose, material, visibility and events', () {
    final rig = read(source);
    expect(rig.animations, ['open']);
    expect(rig.nodes.values.where((v) => v.joint), hasLength(2));
    expect(rig.nodes['shell']!.material, 'alloy');
    final vectors = fixture('gripper-vectors');
    final bindings = <String, AnimationBinding>{
      for (final e in (vectors['bindings'] as Json).entries)
        e.key: AnimationBinding(
          start: (e.value['start'] as List)
              .map((x) => (x as num).toDouble())
              .toList(),
          end: (e.value['end'] as List)
              .map((x) => (x as num).toDouble())
              .toList(),
        ),
    };
    final clip = AnimationClip.compile(
      fixture('gripper'),
      bindings,
      rig: AnimationRig.fromJson(rig.toJson()),
      effects: {'pulse'},
    );
    for (final row in vectors['samples']) {
      final frame = clip.sampleFrame(row['ms'].toDouble());
      final socket = frame['world']['outlet'];
      for (var i = 0; i < 3; i++) {
        expect(socket[i + 12], closeTo(row['outlet'][i], 1e-6));
      }
      expect(frame['activeEffects'].isNotEmpty, row['active']);
    }
    expect(clip.sample(500)['shell']!.emissive, 5);
    expect(clip.sample(900)['beacon']!.visible, false);
    final cursor = clip.start(audio: true);
    expect(
      (cursor.advance(1000)['events'] as List).map((e) => [e['id'], e['t']]),
      vectors['events'],
    );
    expect(cursor.seek(500)['activeEffects'].single['ageMs'], 250);
    expect(cursor.seek(750)['activeEffects'], isEmpty);
  });
  test(
    'reject external resources, oversized or inconsistent buffers and unbound animation',
    () {
      for (final mutate in <void Function(Json)>[
        (d) => d['buffers'][0]['uri'] = 'file.bin',
        (d) => d['images'] = [
          {'uri': 'texture.png'},
        ],
        (d) => d['materials'][0]['pbrMetallicRoughness']['baseColorTexture'] = {
          'index': 0,
        },
        (d) => d['bufferViews'][0]['byteLength'] = 4194305,
        (d) => d['nodes'][1]['children'] = [0],
        (d) => d['nodes'][2]['name'] = 'absent',
        (d) => d['skins'][0]['joints'] = [1, 1],
        (d) => d['animations'][0]['channels'][0]['target']['node'] = 2,
        (d) => d['accessors'][0]['count'] = 90000,
        (d) => d['accessors'][1]['sparse'] = {},
        (d) =>
            d['animations'][0]['samplers'][0]['interpolation'] = 'CUBICSPLINE',
      ]) {
        expect(() => read(change(mutate)), throwsA(isA<AnimationProblem>()));
      }
      expect(
        () => read(source.sublist(0, 32)),
        throwsA(isA<AnimationProblem>()),
      );
      for (final view in [0, 2, 3, 4, 6, 7]) {
        final copy = Uint8List.fromList(source);
        final offset =
            binOffset + (original['bufferViews'][view]['byteOffset'] as int);
        copy.fillRange(offset, offset + 4, 255);
        expect(
          () => read(copy),
          throwsA(isA<AnimationProblem>()),
          reason: 'bad data in view $view',
        );
      }
    },
  );
}
