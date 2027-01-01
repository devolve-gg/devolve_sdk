import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:devolve_animation/records.dart';
import 'package:devolve_core/devolve_core.dart';
import 'package:test/test.dart';

final baseline =
    jsonDecode(
          File('lib/src/spec/launch-strike.json').readAsStringSync(),
        )
        as Json;
const full = AnimationFeatures(
  editor: true,
  read: true,
  write: true,
  effects: true,
);
const raise = <Json>[
  {'op': 'setKeyValue', 'track': 'jump', 'key': 'j1', 'value': 1.5},
];

Future<AnimationSlot> open(
  AnimationStore store, [
  AnimationFeatures flags = full,
]) => AnimationSlot.open(
  store: store,
  session: 'trial',
  slot: 'launch',
  baseline: baseline,
  bindings: {
    'actor': AnimationBinding(start: [0, 0, 0], end: [0, 0, -2]),
  },
  effects: {'landing-dust'},
  features: flags,
);

void main() {
  test(
    'all sixteen feature combinations gate independent capabilities',
    () async {
      for (var mask = 0; mask < 16; mask++) {
        final flags = AnimationFeatures(
          editor: mask & 1 != 0,
          read: mask & 2 != 0,
          write: mask & 4 != 0,
          effects: mask & 8 != 0,
        );
        final store = _Empty();
        final slot = await open(store, flags);
        expect(store.loads, flags.read ? 1 : 0);
        expect(slot.draft != null, flags.editor);
        expect(slot.canSave, flags.editor && flags.read && flags.write);
        expect(slot.clip.eventsBetween(0, 700).map((e) => e['kind']), [
          'marker',
          if (flags.effects) 'effect',
        ]);
        slot.close();
        expect(slot.canSave, isFalse);
      }
    },
  );
  test(
    'public record CAS, two clients, rollback and recovery on loopback',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      const did = 'did:plc:player', collection = 'com.example.workshop.action';
      const uri = 'at://$did/$collection/launch';
      final store = PublicAnimationStore(
        PlayerSession.withAccessToken(
          did: did,
          pdsUrl: Uri.parse('http://127.0.0.1:${server.port}'),
          accessToken: 'local',
        ).publicRecords(collection),
      );
      String? cid;
      Json? record;
      var requests = 0, writes = 0;
      final firstWrite = Completer<void>(), release = Completer<void>();
      server.listen((r) async {
        requests++;
        final res = r.response;
        res.headers.contentType = ContentType.json;
        void send(Json value, [int status = 200]) {
          res.statusCode = status;
          res.write(jsonEncode(value));
        }

        try {
          expect(r.headers.value('authorization'), 'Bearer local');
          if (r.method == 'GET') {
            expect(r.uri.path, '/xrpc/com.atproto.repo.getRecord');
            expect(r.uri.queryParameters, {
              'repo': did,
              'collection': collection,
              'rkey': 'launch',
            });
            if (record == null) {
              send({'error': 'RecordNotFound'}, 400);
            } else {
              send({'uri': uri, 'cid': cid, 'value': record});
            }
          } else {
            expect(r.uri.path, '/xrpc/com.atproto.repo.putRecord');
            final body = jsonDecode(await utf8.decoder.bind(r).join()) as Json;
            expect(body['collection'], collection);
            expect(body['rkey'], 'launch');
            expect(body['repo'], did);
            expect(body.containsKey('swapRecord'), isTrue);
            if (body['swapRecord'] != cid) {
              send({'error': 'InvalidSwap'}, 400);
            } else {
              if (writes == 0) {
                firstWrite.complete();
                await release.future;
              }
              record = body['record'] as Json;
              expect(record!.keys, unorderedEquals([r'$type', 'animation']));
              expect(record!['animation'], isA<String>());
              cid = 'v${++writes}';
              send({'uri': uri, 'cid': cid});
            }
          }
        } finally {
          await res.close();
        }
      });
      final a = await open(store), b = await open(store);
      expect(a.source, AnimationSource.empty);
      final d = a.draft!..edit(raise);
      await expectLater(
        a.save(expectedRevision: 0, confirmed: true),
        throwsStateError,
      );
      await expectLater(
        a.save(expectedRevision: 1, confirmed: false),
        throwsStateError,
      );
      expect(requests, 2);
      final first = a.save(expectedRevision: 1, confirmed: true);
      await firstWrite.future;
      expect(a.canSave, isFalse);
      await expectLater(
        a.save(expectedRevision: 1, confirmed: true),
        throwsStateError,
      );
      d.edit([
        {'op': 'rename', 'id': 'later'},
      ]);
      release.complete();
      expect(await first, 'v1');
      expect(d.dirty, isTrue);
      expect(jsonDecode(record!['animation'])['id'], baseline['id']);
      final conflict = throwsA(
        isA<PlayerRecordException>().having(
          (e) => e.code,
          'code',
          'InvalidSwap',
        ),
      );
      await expectLater(b.save(expectedRevision: 0, confirmed: true), conflict);
      final c = await open(store);
      expect(await a.save(expectedRevision: 2, confirmed: true), 'v2');
      expect(d.dirty, isFalse);
      c.draft!.edit([
        {'op': 'reset'},
      ]);
      await expectLater(c.save(expectedRevision: 1, confirmed: true), conflict);
      expect(c.draft!.dirty, isTrue);
      final snapshot = jsonEncode(record);
      final readOnly = await open(
        store,
        const AnimationFeatures(editor: true, read: true),
      );
      expect(readOnly.canSave, isFalse);
      expect(readOnly.clip.eventsBetween(0, 700).map((e) => e['kind']), [
        'marker',
      ]);
      expect(readOnly.draft!.document['events'], hasLength(2));
      final before = requests;
      final off = await open(
        store,
        const AnimationFeatures(editor: true, write: true),
      );
      expect(off.source, AnimationSource.disabled);
      expect(off.canSave, isFalse);
      expect(off.clip.sample(300)['actor']!.position[1], 1.2);
      expect(requests, before);
      final playback = await open(
        store,
        const AnimationFeatures(read: true, write: true),
      );
      expect(playback.draft, isNull);
      expect(playback.canSave, isFalse);
      expect(playback.clip.sample(300)['actor']!.position[1], 1.5);
      final restored = await open(store);
      expect(restored.source, AnimationSource.saved);
      expect(restored.draft!.document['id'], 'later');
      expect(jsonEncode(record), snapshot);
      expect(writes, 2);
      for (final source in [
        '{',
        jsonEncode({...baseline, 'version': 3}),
        'x' * 65537,
      ]) {
        record!['animation'] = source;
        final old = await open(store);
        expect(old.source, AnimationSource.incompatible);
        expect(old.canSave, isFalse);
        expect(old.clip.sample(300)['actor']!.position[1], 1.2);
        await expectLater(
          old.save(expectedRevision: 0, confirmed: true),
          throwsStateError,
        );
        expect(record!['animation'], source);
      }
      record!['animation'] = jsonEncode(baseline);
      record!['future'] = true;
      expect((await open(store)).canSave, isFalse);
      restored.close();
      expect(restored.draft!.closed, isTrue);
      await expectLater(
        restored.save(expectedRevision: 0, confirmed: true),
        throwsStateError,
      );
    },
  );
  test(
    'storage errors leave fallback playable without granting writes',
    () async {
      final result = await open(_Offline());
      expect(result.source, AnimationSource.unavailable);
      expect(result.canSave, isFalse);
      expect(result.clip.sample(300)['actor']!.position[1], 1.2);
    },
  );
}

class _Offline implements AnimationStore {
  @override
  Future<StoredAnimation?> load(String key) async =>
      throw StateError('offline');
  @override
  Future<String> save(
    String key,
    String source,
    String? expectedRevision,
  ) async => fail('unexpected write');
}

class _Empty implements AnimationStore {
  int loads = 0;
  @override
  Future<StoredAnimation?> load(String key) async {
    loads++;
    return null;
  }

  @override
  Future<String> save(
    String key,
    String source,
    String? expectedRevision,
  ) async => fail('unexpected write');
}
