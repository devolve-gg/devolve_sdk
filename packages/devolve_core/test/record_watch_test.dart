import 'dart:async';
import 'dart:convert';

import 'package:devolve_core/devolve_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const did = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const nsid = 'com.example.chess.move';
const key = 'match42.2';

Map<String, dynamic> document(String identity) => {
  'id': identity,
  'service': [
    {
      'id': '#some-other-service',
      'type': 'AtprotoPersonalDataServer',
      'serviceEndpoint': 'https://wrong.example',
    },
    {
      'id': '$identity#atproto_pds',
      'type': 'AtprotoPersonalDataServer',
      'serviceEndpoint': 'https://pds.example.com',
    },
  ],
};

http.Response row(String cid) => http.Response(
  jsonEncode({
    'uri': 'at://$did/$nsid/$key',
    'cid': cid,
    'value': {r'$type': nsid, 'move': 'e7e5'},
  }),
  200,
);

void main() {
  test(
    'public watch observes absence, versions and deletion, survives a failed read, and stops after take',
    () async {
      var lookups = 0, reads = 0;
      final missing = http.Response('{"error":"RecordNotFound"}', 400);
      final responses = [
        missing,
        missing,
        row('v1'),
        http.Response('offline', 503),
        row('v1'),
        row('v2'),
        missing,
      ];
      final client = MockClient((req) async {
        expect(req.headers.containsKey('authorization'), isFalse);
        expect(req.followRedirects, isFalse);
        if (req.url.host == 'plc.directory') {
          expect(req.url.pathSegments, [did]);
          lookups++;
          return http.Response(jsonEncode(document(did)), 200);
        }
        expect(req.url.origin, 'https://pds.example.com');
        expect(req.url.queryParameters, {
          'repo': did,
          'collection': nsid,
          'rkey': key,
        });
        return responses[reads++];
      });
      final records = PublicRepository(did, client: client).collection(nsid);
      final errors = <Object>[];
      final values = await records
          .watch(key, interval: const Duration(milliseconds: 2))
          .handleError((Object error) {
            errors.add(error);
          })
          .map((row) => row?.cid)
          .take(4)
          .toList();
      expect(values, [null, 'v1', 'v2', null]);
      expect(
        errors.single,
        isA<PlayerRecordException>().having((e) => e.statusCode, 'status', 503),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(lookups, 1);
      expect(reads, responses.length);
    },
  );

  test(
    'watch emits a pre-existing record immediately; paused listeners stop polling',
    () async {
      var reads = 0;
      final player = PlayerSession.authorized(
        did: did,
        pdsUrl: Uri.https('pds.example.com'),
        client: MockClient((_) async => row('v${++reads}')),
      );
      final records = player.publicRecords(nsid);
      final first = Completer<void>(), second = Completer<void>();
      late StreamSubscription<PlayerRecord?> subscription;
      subscription = records
          .watch(key, interval: const Duration(milliseconds: 3))
          .listen((record) {
            if (!first.isCompleted) {
              expect(record?.cid, 'v1');
              subscription.pause();
              first.complete();
            } else {
              expect(record?.cid, 'v2');
              second.complete();
            }
          });
      await first.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(reads, 1);
      subscription.resume();
      await second.future;
      await subscription.cancel();
    },
  );

  test(
    'cancelling an in-flight DID lookup aborts before querying the PDS',
    () async {
      final started = Completer<void>(), aborted = Completer<void>();
      final client = MockClient.streaming((req, _) async {
        expect(req.url.host, 'plc.directory');
        final trigger = (req as http.Abortable).abortTrigger!;
        started.complete();
        await trigger;
        aborted.complete();
        throw http.RequestAbortedException(req.url);
      });
      final records = PublicRepository(did, client: client).collection(nsid);
      final sub = records
          .watch(key)
          .listen((_) => fail('cancelled listener received data'));
      await started.future;
      await sub.cancel();
      await aborted.future;
    },
  );

  test('did:web lookup rejects a mismatched DID or unsafe PDS', () async {
    const webDid = 'did:web:player.example.com';
    var doc = document(did);
    final repo = PublicRepository(
      webDid,
      client: MockClient((req) async {
        expect(
          req.url.toString(),
          'https://player.example.com/.well-known/did.json',
        );
        return http.Response(jsonEncode(doc), 200);
      }),
    );
    await expectLater(repo.collection(nsid).load(key), throwsFormatException);
    doc = document(webDid);
    doc['service'][1]['serviceEndpoint'] = 'http://127.0.0.1';
    await expectLater(repo.collection(nsid).load(key), throwsFormatException);
    expect(
      () => PublicRepository('did:web:local.host/else'),
      throwsFormatException,
    );
    expect(
      () => repo.collection(nsid).watch(key, interval: Duration.zero),
      throwsArgumentError,
    );
  });
}
