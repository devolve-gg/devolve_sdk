import 'package:devolve_publishing/devolve_publishing.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

void main() {
  test(
    'release digest agrees with the gateway for direct releases and sorted capabilities',
    () {
      final cid = fileCid(utf8.encode('example!'));
      expect(
        cid,
        'bafkreiboivi55acoe6vm6ihz35n6h2gnhbhnmreiwinla6p3ldumsadivm',
      );
      final blob = {
        r'$type': 'blob',
        'size': 8,
        'mimeType': 'application/octet-stream',
        'ref': {r'$link': cid},
      };
      final record = <String, dynamic>{
        r'$type': buildCollection,
        'entry': 'index.html',
        'files': [
          for (final path in [
            'worker.wasm',
            'index.html',
            'guide.md',
            'texture.png',
          ])
            {'path': path, 'blob': blob},
        ],
        'services': ['stateless-worker'],
        'worker': {
          'abi': 1,
          'module': 'worker.wasm',
          'operations': {
            'apply': {
              'callers': ['player', 'guest'],
              'capabilities': ['match.create'],
            },
          },
        },
        'agent': {
          'label': ' Design 🧭 ',
          'instructions': 'guide.md',
          'collection': 'com.example.design',
          'blobTypes': ['image/png', 'application/octet-stream'],
        },
      };
      expect(manifestKey(record), 'b8e289f36fd39989f575b1bd0735c377');
      final optimized = manifestKey({
        ...record,
        'startup': {
          'critical': ['texture.png'],
          'deferred': ['guide.md'],
        },
      });
      expect(optimized, isNot(manifestKey(record)));
      expect(
        optimized,
        manifestKey({
          ...record,
          'startup': {
            'deferred': ['guide.md'],
            'critical': ['texture.png'],
          },
        }),
      );
      for (final invalid in [
        {
          'critical': ['index.html'],
        },
        {
          'critical': ['missing.js'],
        },
        {
          'critical': ['guide.md'],
          'preload': ['guide.md'],
        },
        {
          'eager': ['texture.png'],
        },
      ]) {
        expect(
          () => manifestKey({...record, 'startup': invalid}),
          throwsFormatException,
        );
      }
      record['playerCollections'] = [
        'com.example.progress',
        'com.example.assets',
      ];
      final withSaves = manifestKey(record);
      expect(withSaves, isNot('2b9df8286cdb0c12511bed578dc1a3d8'));
      record['playerCollections'] = [
        'com.example.assets',
        'com.example.progress',
      ];
      expect(manifestKey(record), withSaves);
      record['playerCollections'] = ['*'];
      expect(() => manifestKey(record), throwsFormatException);
      for (final collection in [
        'gg.devolve.world',
        'gg.devolve.game.catalog',
      ]) {
        record['playerCollections'] = [collection];
        expect(() => manifestKey(record), throwsFormatException);
      }
    },
  );

  test(
    'room-worker authorization and tick policy are part of the build key',
    () {
      final cid = fileCid(utf8.encode('example!'));
      final blob = {
        r'$type': 'blob',
        'size': 8,
        'mimeType': 'application/octet-stream',
        'ref': {r'$link': cid},
      };
      final worldPolicy = {
        'capacity': 2,
        'tickHz': 20,
        'callers': ['player', 'guest'],
      };
      final record = <String, dynamic>{
        r'$type': buildCollection,
        'entry': 'index.html',
        'files': [
          for (final path in ['worker.wasm', 'index.html'])
            {'path': path, 'blob': blob},
        ],
        'services': ['stateless-worker', 'stateful-worker'],
        'worker': {
          'abi': 1,
          'module': 'worker.wasm',
          'operations': <String, dynamic>{},
          'world': worldPolicy,
        },
      };
      expect(manifestKey(record), 'cb240fc8fec63ac57b5229eeb93546d1');
      expect(
        () => manifestKey({
          ...record,
          'services': ['stateless-worker'],
        }),
        throwsFormatException,
      );
      worldPolicy['tickHz'] = 61;
      expect(() => manifestKey(record), throwsFormatException);
      worldPolicy['tickHz'] = 60;
      worldPolicy['capacity'] = 65;
      expect(() => manifestKey(record), throwsFormatException);
    },
  );

  test(
    'Wasm ABI v2 rejects a missing body and enforces exported memory/alloc/on_step signatures',
    () {
      // Core Wasm with zero imports, one memory, alloc and the timed on_step.
      final bytes = Uint8List.fromList([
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
      expect(() => validateWorker(bytes), returnsNormally);
      expect(
        () => validateWorker(bytes.sublist(0, bytes.length - 1)),
        throwsFormatException,
      );
      // Corrupt the on_step timestamp type (i64 -> i32).
      bytes[19] = 127;
      expect(() => validateWorker(bytes), throwsFormatException);
    },
  );

  test(
    'inspectRelease parses top-level listing fields in devolve.json and keeps devolve.json optional',
    () async {
      final html = Uint8List.fromList(utf8.encode('<!doctype html><title>G</title>'));
      final icon = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final shot = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10, 0]);

      // Optional devolve.json on check/preview
      final bare = await inspectRelease([
        ReleaseFile('index.html', html.length, () async => html),
      ]);
      expect(bare.listing, isNull);
      expect(bare.services, isEmpty);

      // Top-level listing fields without requiring boilerplate "services": []
      final manifestBytes = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'format': 1,
            'name': 'Thrust Pad',
            'tagline': 'Feather your thrusters onto narrow landing pads.',
            'description': 'Precision gravity lander with fuel management.',
            'icon': 'cover.png',
            'screenshots': ['shot-1.png'],
            'tags': ['arcade', 'physics'],
            'players': {'min': 1, 'max': 1},
            'version': '1.0.0',
          }),
        ),
      );
      final withListing = await inspectRelease([
        ReleaseFile('devolve.json', manifestBytes.length, () async => manifestBytes),
        ReleaseFile('index.html', html.length, () async => html),
        ReleaseFile('cover.png', icon.length, () async => icon),
        ReleaseFile('shot-1.png', shot.length, () async => shot),
      ]);
      final listing = withListing.listing!;
      expect(listing.name, 'Thrust Pad');
      expect(listing.tagline, 'Feather your thrusters onto narrow landing pads.');
      expect(listing.description, 'Precision gravity lander with fuel management.');
      expect(listing.iconPath, 'cover.png');
      expect(listing.icon?.mimeType, 'image/png');
      expect(listing.icon?.bytes, icon);
      expect(listing.screenshotPaths, ['shot-1.png']);
      expect(listing.screenshots, hasLength(1));
      expect(listing.tags, ['arcade', 'physics']);
      expect(listing.players, (min: 1, max: 1));
      expect(listing.version, '1.0.0');
      expect(withListing.report()['listing'], {
        'name': 'Thrust Pad',
        'tagline': 'Feather your thrusters onto narrow landing pads.',
        'description': 'Precision gravity lander with fuel management.',
        'icon': 'cover.png',
        'screenshots': ['shot-1.png'],
        'tags': ['arcade', 'physics'],
        'players': {'min': 1, 'max': 1},
        'version': '1.0.0',
      });

      // Unknown top-level field is rejected
      final unknownField = Uint8List.fromList(
        utf8.encode(jsonEncode({'format': 1, 'unknownKey': 'nope'})),
      );
      await expectLater(
        inspectRelease([
          ReleaseFile('devolve.json', unknownField.length, () async => unknownField),
          ReleaseFile('index.html', html.length, () async => html),
        ]),
        throwsFormatException,
      );

      // Missing referenced icon file is rejected
      final missingIcon = Uint8List.fromList(
        utf8.encode(jsonEncode({'format': 1, 'name': 'G', 'icon': 'missing.png'})),
      );
      await expectLater(
        inspectRelease([
          ReleaseFile('devolve.json', missingIcon.length, () async => missingIcon),
          ReleaseFile('index.html', html.length, () async => html),
        ]),
        throwsFormatException,
      );
    },
  );

  test('physicsDescriptor accepts and rejects allowCustomScenes', () {
    expect(
      physicsDescriptor({
        'engine': 'reactphysics3d',
        'allowCustomScenes': true,
      }),
      {'engine': 'reactphysics3d', 'allowCustomScenes': true},
    );
    expect(
      physicsDescriptor({
        'engine': 'reactphysics3d',
        'allowCustomScenes': false,
      }),
      {'engine': 'reactphysics3d', 'allowCustomScenes': false},
    );
    expect(
      () => physicsDescriptor({
        'engine': 'reactphysics3d',
        'allowCustomScenes': 'yes',
      }),
      throwsFormatException,
    );
  });
}
