import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

Uint8List _bytes(Object data) =>
    Uint8List.fromList(utf8.encode(data is String ? data : jsonEncode(data)));

ReleaseFile _file(String path, Uint8List bytes) =>
    ReleaseFile(path, bytes.length, () async => bytes);

Future<ReleaseBuild> _inspect(Map<String, dynamic> config) => inspectRelease([
  _file('devolve.json', _bytes({'format': 1, ...config})),
  _file('index.html', _bytes('<!doctype html>')),
]);

void main() {
  test('physics block enables defaults or overrides without services', () async {
    final defaults = await _inspect({'physics': {}});
    expect(defaults.services, ['physics']);
    expect(defaults.physics, {'engine': 'reactphysics3d'});
    final custom = await _inspect({
      'physics': {'allowCustomScenes': true},
    });
    expect(custom.services, ['physics']);
    expect(custom.physics, {'engine': 'reactphysics3d', 'allowCustomScenes': true});
  });

  test('inference still validates explicit settings and services', () async {
    for (final config in <Map<String, dynamic>>[
      {'physics': null},
      {'physics': false},
      {'physics': {'engine': null}},
      {'physics': {'engine': 'unknown'}},
      {'physics': {'allowCustomScenes': 'true'}},
      {'physics': {'unsupported': true}},
      {'physics': {}, 'services': ['physics', 'physics']},
      {'physics': {}, 'services': ['unknown']},
      {'services': ['stateless-worker']},
    ]) {
      await expectLater(_inspect(config), throwsFormatException, reason: '$config');
    }
  });

  test('inspectRelease validates physics capability without physics.json and produces a deterministic manifestKey', () async {
    final devolveJson = _bytes({
      'format': 1,
      'name': 'Starfall Courtyard',
      'entry': 'index.html',
      'services': ['physics'],
      'physics': {
        'engine': 'reactphysics3d',
        'callers': ['player', 'guest'],
      },
    });
    final indexHtml = _bytes('<!doctype html><title>Courtyard</title>');

    final build = await inspectRelease([
      _file('devolve.json', devolveJson),
      _file('index.html', indexHtml),
    ]);
    expect(build.services, ['physics']);
    expect(build.physics, {
      'engine': 'reactphysics3d',
      'callers': ['guest', 'player'],
    });

    final manifest = {
      r'$type': buildCollection,
      'entry': build.entry,
      'services': build.services,
      'physics': build.physics,
      'files': [
        {
          'path': 'index.html',
          'blob': {
            r'$type': 'blob',
            'ref': {r'$link': fileCid(indexHtml)},
            'mimeType': 'text/html',
            'size': indexHtml.length,
          },
        },
      ],
    };
    final key = manifestKey(manifest);
    expect(key, matches(buildKey));

    final inferred = await _inspect({
      'physics': {'callers': ['player', 'guest']},
    });
    expect(
      manifestKey({
        ...manifest,
        'services': inferred.services,
        'physics': inferred.physics,
      }),
      key,
    );
    // The shorthand applies to devolve.json only.
    expect(() => manifestKey({...manifest, 'services': []}), throwsFormatException);
    expect(() => manifestKey({...manifest, 'physics': {}}), throwsFormatException);
  });

  test('inspectRelease allows combining physics and room-worker in one release', () async {
    final indexHtml = _bytes('<!doctype html>');
    final wasmBytes = Uint8List.fromList([
      0, 97, 115, 109, 1, 0, 0, 0, // header
      1, 14, 2, // type section: 2 types
      96, 1, 127, 1, 127, // (i32) -> (i32)
      96, 4, 127, 126, 127, 127, 1, 127, // (i32,i64,i32,i32) -> (i32)
      3, 3, 2, 0, 1, // function section
      5, 3, 1, 0, 1, // memory section (1 page)
      7, 28, 3, // export section
      6, 109, 101, 109, 111, 114, 121, 2, 0, // memory
      5, 97, 108, 108, 111, 99, 0, 0, // alloc
      7, 111, 110, 95, 115, 116, 101, 112, 0, 1, // on_step
      10, 11, 2, // code section
      4, 0, 65, 0, 11, // alloc: i32.const 0; end
      4, 0, 65, 0, 11, // on_step: i32.const 0; end
    ]);
    final worker = {
      'abi': 1,
      'module': 'referee.wasm',
      'operations': {
        'apply': {
          'callers': ['player', 'guest'],
          'capabilities': ['state.read', 'state.write'],
        },
      },
      'world': {
        'callers': ['player', 'guest'],
        'tickHz': 20,
        'capacity': 16,
      },
    };
    Future<ReleaseBuild> inspect(Map<String, dynamic> config) => inspectRelease([
      _file('devolve.json', _bytes({'format': 1, ...config})),
      _file('index.html', indexHtml),
      _file('referee.wasm', wasmBytes),
    ]);
    final build = await inspect({'physics': {}, 'worker': worker});
    expect(build.services, ['physics', 'stateful-worker', 'stateless-worker']);
    expect(build.physics, {'engine': 'reactphysics3d'});
    expect(build.worker?['module'], 'referee.wasm');
    final partial = await inspect({
      'services': ['physics', 'stateless-worker'],
      'worker': worker,
    });
    expect(partial.services, build.services);
    expect(partial.physics, build.physics);
    final standalone = {...worker}..remove('world');
    expect((await inspect({'worker': standalone})).services, ['stateless-worker']);
    await expectLater(
      inspect({'services': ['stateful-worker'], 'worker': standalone}),
      throwsFormatException,
    );
  });

  test('inspectRelease defaults physics engine when omitted and rejects legacy physics.json config key', () async {
    final indexHtml = _bytes('<!doctype html>');
    final minimalPhysics = _bytes({
      'format': 1,
      'entry': 'index.html',
      'services': ['physics'],
    });
    final minimalBuild = await inspectRelease([
      _file('devolve.json', minimalPhysics),
      _file('index.html', indexHtml),
    ]);
    expect(minimalBuild.physics, {'engine': 'reactphysics3d'});

    // Legacy "config": "physics.json" field is rejected cleanly.
    final legacyConfig = _bytes({
      'format': 1,
      'entry': 'index.html',
      'services': ['physics'],
      'physics': {'engine': 'reactphysics3d', 'config': 'physics.json'},
    });
    await expectLater(
      inspectRelease([
        _file('devolve.json', legacyConfig),
        _file('index.html', indexHtml),
      ]),
      throwsFormatException,
    );

    // Declaring room-worker without a worker descriptor is still rejected.
    final missingWorkerDescriptor = _bytes({
      'format': 1,
      'entry': 'index.html',
      'services': ['physics', 'stateful-worker'],
      'physics': {'engine': 'reactphysics3d'},
    });
    await expectLater(
      inspectRelease([
        _file('devolve.json', missingWorkerDescriptor),
        _file('index.html', indexHtml),
      ]),
      throwsFormatException,
    );
  });
}
