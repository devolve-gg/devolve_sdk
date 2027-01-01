import 'dart:convert';
import 'dart:io';

import 'package:devolve_worlds/devolve_worlds.dart';
import 'package:test/test.dart';

void main() {
  const game = 'at://did:plc:studio/gg.devolve.game.catalog/chess';
  final createdAt = DateTime.utc(2026, 12, 12, 10);
  final expiresAt = createdAt.add(const Duration(hours: 1));
  final valid = {
    r'$type': worldCollection,
    'game': game,
    'capacity': 4,
    'listed': true,
    'status': 'active',
    'createdAt': createdAt.toIso8601String(),
  };

  test('Dart enums match every known value in the world lexicon', () {
    final schema = jsonDecode(
      File(
        '../../lexicons/gg.devolve.world.json',
      ).readAsStringSync(),
    );
    expect(schema['id'], worldCollection);
    final record = schema['defs']['main']['record'];
    final fields = record['properties'];
    expect(fields['listed']['type'], 'boolean');
    expect(record['required'], isNot(contains('expiresAt')));
    for (final field in <String, List<WorldValue>>{
      'hosting': WorldHosting.values,
      'status': WorldStatus.storedValues,
    }.entries) {
      expect(
        field.value.map((item) => item.wireValue),
        unorderedEquals(fields[field.key]['knownValues'] as List),
      );
    }
  });

  test('all world modes round-trip with and without expiresAt', () {
    for (final listed in const [true, false]) {
      for (final hosting in WorldHosting.values) {
        for (final status in WorldStatus.storedValues) {
          for (final expiry in <DateTime?>[null, expiresAt]) {
            final world = WorldRecordData(
              gameUri: game,
              listed: listed,
              hosting: hosting,
              status: status,
              capacity: 4,
              createdAt: createdAt,
              expiresAt: expiry,
              allowedDids: !listed ? ['did:plc:friend'] : null,
              config: {'color': 'green'},
            );
            final json = jsonDecode(jsonEncode(world)) as Map<String, dynamic>;
            expect(json[r'$type'], worldCollection);
            expect(json['listed'], listed);
            expect(json['hosting'], hosting.name);
            expect(json['status'], status.name);
            expect(json.containsKey('expiresAt'), expiry != null);
            final read = WorldRecordData.fromJson(json);
            expect(read.listed, listed);
            expect(read.hosting, hosting);
            expect(read.status, status);
            expect(read.expiresAt, expiry);
            expect(read.toJson(), json);
          }
        }
      }
    }
  });

  test('effectiveStatus derives expired only when optional expiresAt passes', () {
    final permanent = WorldRecordData.fromJson(valid);
    expect(permanent.expiresAt, isNull);
    expect(permanent.isExpired(DateTime.utc(2099, 1, 1)), isFalse);
    expect(permanent.effectiveStatus(DateTime.utc(2099, 1, 1)), WorldStatus.active);

    final timed = WorldRecordData.fromJson({
      ...valid,
      'expiresAt': expiresAt.toIso8601String(),
    });
    expect(timed.isExpired(createdAt.add(const Duration(minutes: 30))), isFalse);
    expect(
      timed.effectiveStatus(createdAt.add(const Duration(minutes: 30))),
      WorldStatus.active,
    );
    expect(timed.isExpired(expiresAt), isTrue);
    expect(timed.effectiveStatus(expiresAt), WorldStatus.expired);
  });

  test('legacy records preserve extra data and never infer a hosting mode', () {
    final data = {...valid, 'custom': 'kept'};
    final world = WorldRecordData.fromJson(data);
    expect(world.hosting, isNull);
    expect(world.toJson(), data);
  });

  test('inviteHash and allowedDids work independently of listed', () {
    final ids = ['did:plc:friend'];
    final hash = 'ab' * 32;
    final listedPrivate = WorldRecordData.fromJson({
      ...valid,
      'listed': true,
      'inviteHash': hash,
    });
    expect(listedPrivate.listed, isTrue);
    expect(listedPrivate.inviteHash, hash);

    final both = WorldRecordData.fromJson({
      ...valid,
      'listed': false,
      'inviteHash': hash.toUpperCase(),
      'allowedDids': ids,
    });
    ids.clear();
    expect(both.allowedDids, {'did:plc:friend'});
    expect(both.toJson()['inviteHash'], hash);
    expect(both.toJson()['allowedDids'], ['did:plc:friend']);

    for (final invalid in <Map<String, dynamic>>[
      {'allowedDids': []},
      {
        'allowedDids': ['invalid'],
      },
      {'allowedDids': null, 'inviteHash': hash},
      {'inviteHash': null},
      {'inviteHash': 'xyz'},
      {
        'inviteHash': 'z' * 64,
        'allowedDids': ['did:plc:friend'],
      },
    ]) {
      expect(
        () => WorldRecordData.fromJson({...valid, ...invalid}),
        throwsFormatException,
      );
    }
  });

  test('complete records validate fields and managed capacity', () {
    for (final invalid in <Map<String, dynamic>>[
      {r'$type': 'gg.devolve.game.catalog'},
      {'game': 'other'},
      {'capacity': 0},
      {'capacity': 257},
      {'capacity': 65, 'hosting': 'managed'},
      {'listed': 'true'},
      {'listed': null},
      {'status': 'open'},
      {'status': 'closed'},
      {'status': 'expired'},
      {'hosting': 'auto'},
      {'hosting': 1},
      {'createdAt': 'missing'},
      {'expiresAt': 'not-a-date'},
      {'expiresAt': valid['createdAt']},
      {'endpoint': 'https://example.org'},
      {'invite': 'secret'},
      {'ticket': 'credential'},
      {'endpoint': 'wss://example.org/play/world?invite=secret'},
      {'endpoint': 'wss://example.org/play/world?ticket=credential'},
      {'label': 'x' * 121},
    ]) {
      expect(
        () => WorldRecordData.fromJson({...valid, ...invalid}),
        throwsFormatException,
        reason: invalid.toString(),
      );
    }
    expect(
      WorldRecordData.fromJson({
        ...valid,
        'hosting': 'publisher',
        'capacity': 256,
      }).capacity,
      256,
    );
    expect(
      WorldRecordData.fromJson({
        ...valid,
        'hosting': 'managed',
        'capacity': 64,
      }).capacity,
      64,
    );
  });

  for (final host in ['did:plc:studio', 'did:plc:player']) {
    test('world owned by $host refers to the game publisher', () {
      final id = WorldId(host, '3k2a222222222');
      final world = WorldRecord.fromJson(id, {
        'game': 'at://did:plc:studio/gg.devolve.game.catalog/chess',
        'listed': false,
        'expiresAt': '2026-12-12T13:00:00+01:00',
        'allowedDids': ['did:plc:player'],
      });
      expect(
        world.id.atUri,
        'at://$host/gg.devolve.world/3k2a222222222',
      );
      expect(world.publisherDid, 'did:plc:studio');
      expect(world.listed, isFalse);
      expect(world.status, isNull);
      expect(world.hosting, isNull);
      expect(world.expiresAt, DateTime.utc(2026, 12, 12, 12));
      expect(world.allowedDids, {'did:plc:player'});
    });
  }

  test('malformed restrictions cannot be interpreted as unrestricted', () {
    const id = WorldId('did:web:studio.example', 'key');
    final world = WorldRecord.fromJson(id, {
      'game': 'at://did:web:studio.example/wrong.collection/key',
    });
    expect(world.publisherDid, isNull);
    expect(
      () => WorldRecord.fromJson(id, {'allowedDids': []}),
      throwsFormatException,
    );
  });
}
