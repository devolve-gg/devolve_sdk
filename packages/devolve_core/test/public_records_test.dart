import 'dart:convert';

import 'package:devolve_core/devolve_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  const did = 'did:plc:player', collection = 'com.example.chess.progress';
  final pds = Uri.parse('https://pds.example');
  const uri = 'at://$did/$collection/main';
  final guest = GuestPlayerSession(
    did: did,
    handle: '',
    session: 'appview-session',
    sessionExpiresAt: DateTime.utc(2030),
    pdsUrl: pds,
    pdsAccessJwt: 'pds-token',
  );

  test('both player session types open multiple game collections', () {
    final client = MockClient(
      (_) async => throw StateError('Unexpected request'),
    );
    addTearDown(client.close);
    final players = <PlayerSession>[
      guest,
      PlayerSession.authorized(did: did, pdsUrl: pds, client: client),
    ];
    for (final player in players) {
      for (final name in [collection, 'com.example.chess.pieceSet']) {
        final records = player.publicRecords(name);
        expect(records.did, player.did);
        expect(records.collection, name);
      }
    }
  });

  test(
    'guest saves use PDS credentials, the slot key and conditional writes',
    () async {
      final requests = <Map<String, dynamic>>[];
      final client = MockClient((req) async {
        expect(req.url.toString(), '$pds/xrpc/com.atproto.repo.putRecord');
        expect(req.headers['authorization'], 'Bearer pds-token');
        expect(req.followRedirects, isFalse);
        requests.add(jsonDecode(req.body) as Map<String, dynamic>);
        return http.Response(jsonEncode({'uri': uri, 'cid': 'version'}), 200);
      });
      final slots = guest.publicRecords(collection, client: client);
      final fields = {'name': '♟'};
      expect(await slots.save('main', fields), 'version');
      expect(requests.first, {
        'repo': did,
        'collection': collection,
        'rkey': 'main',
        'record': {r'$type': collection, 'name': '♟'},
      });
      await slots.save('main', fields, createOnly: true);
      expect(requests.last.containsKey('swapRecord'), isTrue);
      expect(requests.last['swapRecord'], isNull);
      await slots.save('main', fields, expectedCid: 'prior');
      expect(requests.last['swapRecord'], 'prior');
      await expectLater(slots.save('..', fields), throwsArgumentError);
      await expectLater(
        slots.save('main', {r'$type': 'com.other.type'}),
        throwsArgumentError,
      );
      expect(requests, hasLength(3));
    },
  );

  test(
    'load distinguishes an empty slot from a failed read or a mismatched response',
    () async {
      Map<String, dynamic> reply = {'error': 'RecordNotFound'};
      var status = 400;
      final PlayerSession player = PlayerSession.authorized(
        did: did,
        pdsUrl: pds,
        client: MockClient((req) async {
          expect(req.url.path, '/xrpc/com.atproto.repo.getRecord');
          expect(req.url.queryParameters, {
            'repo': did,
            'collection': collection,
            'rkey': 'main',
          });
          return http.Response(jsonEncode(reply), status);
        }),
      );
      final slots = player.publicRecords(collection);
      expect(await slots.load('main'), isNull);
      status = 403;
      await expectLater(
        slots.load('main'),
        throwsA(isA<PlayerRecordException>()),
      );
      status = 200;
      reply = {
        'uri': uri,
        'cid': 'latest',
        'value': {r'$type': collection, 'level': 7},
      };
      final record = (await slots.load('main'))!;
      expect(record.cid, 'latest');
      expect(record.value['level'], 7);
      reply['uri'] = 'at://another';
      await expectLater(slots.load('main'), throwsFormatException);
    },
  );

  test('reports version conflicts and rejects insecure PDS origins', () async {
    final client = MockClient(
      (req) async => http.Response('{"error":"InvalidSwap"}', 400),
    );
    final slots = guest.publicRecords(collection, client: client);
    await expectLater(
      slots.save('main', {}, expectedCid: 'old'),
      throwsA(
        isA<PlayerRecordException>().having(
          (e) => e.code,
          'code',
          'InvalidSwap',
        ),
      ),
    );
    expect(
      () => PlayerSession.authorized(
        did: did,
        pdsUrl: Uri.parse('http://pds.example'),
        client: client,
      ).publicRecords(collection),
      throwsArgumentError,
    );
  });

  test('update retries on InvalidSwap and delete removes the record', () async {
    Map<String, dynamic>? stored;
    var version = 0;
    var injectConflict = true;
    final deleted = <Map<String, dynamic>>[];

    final client = MockClient((req) async {
      if (req.url.path == '/xrpc/com.atproto.repo.getRecord') {
        if (stored == null) {
          return http.Response('{"error":"RecordNotFound"}', 400);
        }
        return http.Response(
          jsonEncode({'uri': uri, 'cid': 'cid-$version', 'value': stored}),
          200,
        );
      }
      if (req.url.path == '/xrpc/com.atproto.repo.putRecord') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        if (injectConflict) {
          injectConflict = false;
          version++;
          stored = {r'$type': collection, 'count': 10};
          return http.Response('{"error":"InvalidSwap"}', 400);
        }
        final expected = body['swapRecord'];
        if (stored == null && expected != null) {
          return http.Response('{"error":"InvalidSwap"}', 400);
        }
        if (stored != null && expected != 'cid-$version') {
          return http.Response('{"error":"InvalidSwap"}', 400);
        }
        version++;
        stored = body['record'] as Map<String, dynamic>;
        return http.Response(
          jsonEncode({'uri': uri, 'cid': 'cid-$version'}),
          200,
        );
      }
      if (req.url.path == '/xrpc/com.atproto.repo.deleteRecord') {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        deleted.add(body);
        stored = null;
        return http.Response('', 204);
      }
      fail('Unexpected path ${req.url.path}');
    });

    final slots = guest.publicRecords(collection, client: client);
    final updated = await slots.update('main', (current) {
      final count = (current?['count'] as int?) ?? 0;
      return {'count': count + 1};
    });
    expect(updated.cid, 'cid-2');
    expect(updated.value['count'], 11);

    await slots.delete('main', expectedCid: 'cid-2');
    expect(deleted.single, {
      'repo': did,
      'collection': collection,
      'rkey': 'main',
      'swapRecord': 'cid-2',
    });
    expect(await slots.load('main'), isNull);
  });
}
