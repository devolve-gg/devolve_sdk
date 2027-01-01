import 'dart:convert';
import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'worker resolves a pinned build across PDSes and checks moderation on cache hits',
    () async {
      const publisher = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const storage = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      const gameKey = 'al5sejmco4lf3';
      final wasm = File('test/fixtures/counter.wasm').readAsBytesSync();
      final blobCid = fileCid(wasm);
      final html = utf8.encode('<h1>Game</h1>');
      Json blob(List<int> bytes) => {
        r'$type': 'blob',
        'size': bytes.length,
        'mimeType': 'application/octet-stream',
        'ref': {r'$link': fileCid(bytes)},
      };
      final manifest = {
        r'$type': buildCollection,
        'entry': 'index.html',
        'services': ['stateless-worker', 'stateful-worker'],
        'files': [
          {'path': 'index.html', 'blob': blob(html)},
          {'path': 'worker.wasm', 'blob': blob(wasm)},
        ],
        'worker': {
          'abi': 1,
          'module': 'worker.wasm',
          'operations': <String, dynamic>{},
          'world': {
            'capacity': 2,
            'tickHz': 20,
            'callers': ['guest'],
          },
        },
      };
      final key = manifestKey(manifest);
      final buildUri = 'at://$storage/$buildCollection/$key';
      final recordCid = 'bafyrei${'a' * 52}';
      var listedCid = recordCid;
      var blocked = false;
      var blobReads = 0;

      final primaryPds = await HttpServer.bind('127.0.0.1', 0);
      final storagePds = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() async {
        await primaryPds.close(force: true);
        await storagePds.close(force: true);
      });
      String origin(HttpServer server) => 'http://127.0.0.1:${server.port}';

      primaryPds.listen((request) async {
        final did = request.uri.pathSegments.last;
        if (did == publisher || did == storage) {
          request.response.write(
            jsonEncode({
              'id': did,
              'service': [
                {
                  'id': '#atproto_pds',
                  'type': 'AtprotoPersonalDataServer',
                  'serviceEndpoint': origin(
                    did == publisher ? primaryPds : storagePds,
                  ),
                },
              ],
            }),
          );
        } else if (request.uri.queryParameters['collection'] ==
                catalogCollection &&
            request.uri.queryParameters['repo'] == publisher) {
          request.response.write(
            jsonEncode({
              'value': {
                'build': {'uri': buildUri, 'cid': listedCid},
              },
            }),
          );
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      storagePds.listen((request) async {
        final query = request.uri.queryParameters;
        if (query['repo'] == storage &&
            query['collection'] == buildCollection &&
            query['rkey'] == key) {
          request.response.write(
            jsonEncode({'uri': buildUri, 'cid': recordCid, 'value': manifest}),
          );
        } else if (query['did'] == storage && query['cid'] == blobCid) {
          blobReads++;
          request.response.add(wasm);
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });

      final loader = PdsWasmModuleLoader(
        plcDirectoryUrl: origin(primaryPds),
        allowPrivateNetwork: true,
        isDidBlocked: (did) => blocked && did == storage,
      );
      addTearDown(loader.close);
      final config = {
        'game': 'at://$publisher/$catalogCollection/$gameKey',
        'blob': blobCid,
      };
      expect(await loader.load(config), wasm);
      expect(await loader.load(config), wasm);
      expect(blobReads, 1);
      await loader.validateRelease(storage, key, recordCid, (
        bytes,
        profile,
      ) async {
        expect(bytes, wasm);
        expect(profile, 'standard');
      });
      expect(blobReads, 2);

      listedCid = 'bafyrei${'b' * 52}';
      await expectLater(loader.load(config), throwsFormatException);
      listedCid = recordCid;
      blocked = true;
      await expectLater(loader.load(config), throwsFormatException);
      expect(blobReads, 2);
    },
  );
}
