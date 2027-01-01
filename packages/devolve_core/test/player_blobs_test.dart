import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const did = 'did:web:player.example.com';
final pds = Uri.https('pds.example.com');
final bytes = Uint8List.fromList([255, 0, 7]);
const fixture = Blob(
  ref: BlobRef(
    link: 'bafkreiecrd5gcsai5ryeccqiicxp55qjhd6om6qnyaftzksz42372wafu4',
  ),
  mimeType: 'application/octet-stream',
  size: 3,
);
Matcher fails(BlobFailure reason) =>
    throwsA(isA<BlobException>().having((e) => e.reason, 'reason', reason));

PublicRepository repository(
  Future<http.StreamedResponse> Function(http.BaseRequest) onGet,
) => PublicRepository(
  did,
  client: MockClient.streaming((req, _) async {
    expect(req.headers.containsKey('authorization'), isFalse);
    expect(req.followRedirects, isFalse);
    if (req.url.host == 'player.example.com') {
      final doc = {
        'id': did,
        'service': [
          {
            'id': '#atproto_pds',
            'type': 'AtprotoPersonalDataServer',
            'serviceEndpoint': pds.origin,
          },
        ],
      };
      return http.StreamedResponse(
        Stream.value(utf8.encode(jsonEncode(doc))),
        200,
      );
    }
    expect(req.url.origin, pds.origin);
    expect(req.url.path, '/xrpc/com.atproto.sync.getBlob');
    expect(req.url.queryParameters, {'did': did, 'cid': fixture.ref.link});
    return onGet(req);
  }),
);

void main() {
  test(
    'guest and OAuth sessions upload exact binary and verify returned metadata',
    () async {
      var guestMode = true;
      Object? reply = fixture.toJson();
      final client = MockClient((req) async {
        expect(req.url.toString(), '$pds/xrpc/com.atproto.repo.uploadBlob');
        expect(req.followRedirects, isFalse);
        expect(req.headers['content-type'], fixture.mimeType);
        expect(
          req.headers['authorization'],
          guestMode ? 'Bearer pds-token' : null,
        );
        expect(req.bodyBytes, bytes);
        return http.Response(jsonEncode({'blob': reply}), 200);
      });
      final guest = GuestPlayerSession(
        did: did,
        handle: '',
        session: 'node-secret',
        sessionExpiresAt: DateTime.utc(2030),
        pdsUrl: pds,
        pdsAccessJwt: 'pds-token',
      );
      expect(
        await guest.uploadBlob(
          bytes,
          mimeType: fixture.mimeType,
          client: client,
        ),
        fixture,
      );
      guestMode = false;
      final player = PlayerSession.authorized(
        did: did,
        pdsUrl: pds,
        client: client,
      );
      expect(
        await player.uploadBlob(bytes, mimeType: fixture.mimeType),
        fixture,
      );
      for (final field in [
        {'size': 2},
        {'size': 3.5},
        {'mimeType': 'image/png'},
        {r'$type': 'record'},
        {
          'ref': {
            r'$link':
                'bafkreihdwdcefgh4dqkjv67uzcmw7ojee6xedzdetojuzjevtenxquvyku',
          },
        },
      ]) {
        reply = {...fixture.toJson(), ...field};
        await expectLater(
          player.uploadBlob(bytes, mimeType: fixture.mimeType),
          fails(BlobFailure.invalid),
        );
      }
    },
  );

  test(
    'anonymous download checks length and digest against the full reference',
    () async {
      var body = bytes;
      final repo = repository(
        (_) async => http.StreamedResponse(Stream.value(body), 200),
      );
      expect(await repo.readBlob(fixture, maxBytes: 3), bytes);
      for (final bad in [
        [255, 0, 8],
        [255],
        [255, 0, 7, 8],
      ]) {
        body = Uint8List.fromList(bad);
        await expectLater(
          repo.readBlob(fixture, maxBytes: 3),
          fails(BlobFailure.invalid),
        );
      }
    },
  );

  test(
    'over-budget declaration or malformed CID fails before DID resolution',
    () async {
      final repo = PublicRepository(
        did,
        client: MockClient((_) => fail('Unexpected request')),
      );
      await expectLater(
        repo.readBlob(fixture, maxBytes: 2),
        fails(BlobFailure.invalid),
      );
      await expectLater(
        repo.readBlob(fixture.copyWith(ref: BlobRef(link: 'bad')), maxBytes: 3),
        fails(BlobFailure.invalid),
      );
    },
  );

  test(
    'stops consuming on first oversized chunk without waiting for EOF',
    () async {
      final stream = StreamController<List<int>>()
        ..add([0, 0])
        ..add([0, 0]);
      final cancelled = Completer<void>();
      stream.onCancel = cancelled.complete;
      final repo = repository(
        (_) async => http.StreamedResponse(stream.stream, 200),
      );
      await expectLater(
        repo.readBlob(fixture, maxBytes: 3),
        fails(BlobFailure.invalid),
      );
      expect(cancelled.isCompleted, isTrue);
      await stream.close();
    },
  );

  test('only authoritative absence is missing', () async {
    for (final (status, body, reason) in [
      (404, '', BlobFailure.missing),
      (410, '', BlobFailure.missing),
      (400, '{"error":"BlobNotFound"}', BlobFailure.missing),
      (
        400,
        '{"error":"InvalidRequest","message":"Blob not found"}',
        BlobFailure.missing,
      ),
      (400, '{"error":"InvalidRequest"}', BlobFailure.unavailable),
      (503, '', BlobFailure.unavailable),
    ]) {
      final repo = repository(
        (_) async =>
            http.StreamedResponse(Stream.value(utf8.encode(body)), status),
      );
      await expectLater(repo.readBlob(fixture, maxBytes: 3), fails(reason));
    }
    final unresolved = PublicRepository(
      did,
      client: MockClient((_) async => http.Response('', 404)),
    );
    await expectLater(
      unresolved.readBlob(fixture, maxBytes: 3),
      fails(BlobFailure.unavailable),
    );
  });

  test(
    'propagates cancellation through the in-flight response stream',
    () async {
      final stop = Completer<void>();
      final repo = repository((req) async {
        final abort = (req as http.Abortable).abortTrigger!;
        Stream<List<int>> chunks() async* {
          yield [255];
          stop.complete();
          await abort;
          throw http.RequestAbortedException(req.url);
        }

        return http.StreamedResponse(chunks(), 200);
      });
      await expectLater(
        repo.readBlob(fixture, maxBytes: 3, abort: stop.future),
        fails(BlobFailure.cancelled),
      );
    },
  );
}
