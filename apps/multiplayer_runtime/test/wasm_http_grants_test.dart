import 'dart:convert';
import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_multiplayer_runtime/multiplayer_runtime.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a shared cached blob uses the live catalog owner and that release’s exact module grants',
    () async {
      const alice = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa',
          bob = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
      const storage = 'did:plc:cccccccccccccccccccccccc',
          game = '3k2a222222222';
      final bytes = File('test/fixtures/http.wasm').readAsBytesSync(),
          cid = fileCid(bytes);
      final releases = <String, Json>{}, catalogs = <String, Json>{};
      for (final did in [alice, bob]) {
        final build = {
          r'$type': buildCollection,
          'entry': 'index.html',
          'services': ['stateless-worker', 'stateful-worker'],
          'files': [
            for (final path in ['http.wasm', 'index.html'])
              {
                'path': path,
                'blob': {
                  r'$type': 'blob',
                  'ref': {r'$link': cid},
                  'size': bytes.length,
                  'mimeType': 'application/octet-stream',
                },
              },
          ],
          'worker': {
            'abi': 2,
            'module': 'http.wasm',
            'operations': <String, dynamic>{},
            'world': {
              'callers': ['player'],
              'capacity': 2,
              'tickHz': 0,
            },
            'http': [
              {
                'module': 'http.wasm',
                'method': 'GET',
                'url': did == alice
                    ? 'https://a.example.org/'
                    : 'https://b.example.org/',
              },
            ],
          },
        };
        final key = manifestKey(build),
            uri = 'at://$storage/$buildCollection/$key';
        final recordCid = "bafyrei${(did == alice ? 'a' : 'b') * 52}";
        releases[key] = {'uri': uri, 'cid': recordCid, 'value': build};
        catalogs[did] = {
          'uri': 'at://$did/$catalogCollection/$game',
          'value': {
            r'$type': catalogCollection,
            'build': {'uri': uri, 'cid': recordCid},
          },
        };
      }
      final pds = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => pds.close(force: true));
      final origin = 'http://127.0.0.1:${pds.port}';
      var fetches = 0;
      var resolveAlice = true;
      pds.listen((request) async {
        final path = request.uri.path, q = request.uri.queryParameters;
        if (path.startsWith('/did:') && (resolveAlice || path != '/$alice')) {
          request.response.write(
            jsonEncode({
              'id': path.substring(1),
              'service': [
                {
                  'id': '#atproto_pds',
                  'type': 'AtprotoPersonalDataServer',
                  'serviceEndpoint': origin,
                },
              ],
            }),
          );
        } else if (path == '/xrpc/com.atproto.repo.getRecord') {
          final row = q['collection'] == catalogCollection
              ? catalogs[q['repo']]
              : releases[q['rkey']];
          request.response.write(jsonEncode(row));
        } else if (path == '/xrpc/com.atproto.sync.getBlob' &&
            q['did'] == storage &&
            q['cid'] == cid) {
          fetches++;
          request.response.add(bytes);
        } else {
          request.response.statusCode = 404;
        }
        await request.response.close();
      });
      final loader = PdsWasmModuleLoader(
        defaultPdsOrigin: origin,
        plcDirectoryUrl: origin,
        allowPrivateNetwork: true,
      );
      addTearDown(loader.close);
      Json config(String did) => {
        'game': 'at://$did/$catalogCollection/$game',
        'blob': cid,
        'http': [
          {'url': 'https://untrusted.example/'},
        ],
      };
      final a = await loader.loadVerified(config(alice)),
          b = await loader.loadVerified(config(bob));
      final authorityRules = await publishedWorkerHttpGrants(
        alice,
        game,
        (did, collection, key) async =>
            collection == catalogCollection ? catalogs[did] : releases[key],
      );
      expect(hashJson(authorityRules), hashJson(a.rules));
      expect(a.rules.single['moduleCid'], cid);
      expect(a.scope, 'g/$alice/$game');
      expect(b.scope, 'g/$bob/$game');
      expect(a.rules.single['url'], 'https://a.example.org/');
      expect(b.rules.single['url'], 'https://b.example.org/');
      expect(fetches, 1);
      // Alias metadata is outside the canonical manifest digest.
      final other = fileCid(utf8.encode('undeclared'));
      releases.values.first['value']['files'][0]['cid'] = other;
      await expectLater(
        loader.loadVerified({...config(alice), 'blob': other}),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('not declared'),
          ),
        ),
      );
      resolveAlice = false;
      await expectLater(
        loader.loadVerified(config(alice)),
        throwsFormatException,
      );
      final local = PdsWasmModuleLoader(allowInlineModules: true);
      addTearDown(local.close);
      final inline = await local.loadVerified({
        ...config(alice),
        'module': base64Encode(bytes),
      });
      expect(inline.rules, isEmpty);
      expect(inline.scope, isNull);
    },
  );
}
