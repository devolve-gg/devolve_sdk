import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

void main() {
  test(
    'catalog pages validate cursors and only allow HTTP games on a local test host',
    () async {
      const did = 'did:web:studio.example.com';
      Future<Json> page(Uri pds, String next) {
        final client = MockClient((request) async {
          expect(request.url.queryParameters['cursor'], 'abc/2');
          return http.Response(
            jsonEncode({
              'records': [
                for (final (key, url) in [
                  ('al5sejmco4lf3', 'https://games.example.com/play'),
                  ('al5sejmco4lf4', 'http://127.0.0.1:4040/play'),
                  ('al5sejmco4lf5', 'http://other.example.com/play'),
                ])
                  {
                    'uri': 'at://$did/$catalogCollection/$key',
                    'cid': 'bafyrei${'a' * 52}',
                    'value': {r'$type': catalogCollection, 'playUrl': url},
                  },
              ],
              'cursor': next,
            }),
            200,
          );
        });
        return ReleaseRepository(
          HubCredentials.delegated(did: did, pdsUrl: pds),
          client,
          client,
        ).listings(cursor: 'abc/2');
      }

      final production = Uri.https('repo.example.com');
      expect((await page(production, 'next'))['records'], hasLength(1));
      final local = await page(Uri.http('127.0.0.1:4040'), '');
      expect(local['records'], hasLength(2));
      expect(local['cursor'], isNull);
      for (final invalid in ['abc/2', 'line\nbreak', 'a' * 2049]) {
        await expectLater(
          page(production, invalid),
          throwsA(isA<PublishingException>()),
        );
      }
    },
  );

  test(
    'production grants and catalog CIDs guard promotion and withdrawal',
    () async {
      const did = 'did:web:studio.example.com', game = 'al5sejmco4lf3';
      final gateway = Uri.parse('https://games.example.com');
      final pds = Uri.parse('https://repo.example.com');
      final manifest = <String, dynamic>{
        r'$type': buildCollection,
        'entry': 'index.html',
        'services': ['stateless-worker'],
        'worker': {
          'module': 'rules.wasm',
          'abi': 1,
          'operations': {
            'make': {
              'callers': ['guest'],
              'capabilities': ['match.create'],
            },
          },
        },
        'files': [
          for (final path in ['index.html', 'rules.wasm'])
            {
              'path': path,
              'blob': {
                r'$type': 'blob',
                'size': 8,
                'mimeType': 'application/octet-stream',
                'ref': {r'$link': fileCid(utf8.encode('example!'))},
              },
            },
        ],
      };
      final releaseCid = 'bafyrei${'a' * 52}',
          listingCid = 'bafyrei${'b' * 52}',
          newCid = 'bafyrei${'c' * 52}';
      final key = manifestKey(manifest);
      final releaseUri = 'at://$did/$buildCollection/$key';
      final listingUri = 'at://$did/$catalogCollection/$game';
      final play = gameUrl(gateway, 'g', did, game).toString();
      var approved = false, writes = 0;
      Json? listing = {
        'uri': listingUri,
        'cid': listingCid,
        'value': {
          r'$type': catalogCollection,
          'name': 'My game',
          'playUrl': play,
          'description': 'Keep this field.',
        },
      };
      http.Response reply(Json data, {int status = 200}) => http.Response(
        jsonEncode(data),
        status,
        headers: {'content-type': 'application/json'},
      );
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/readiness.json')) {
          return reply({
            'missing': [],
            'needsReferee': !approved,
            'release': releaseCid,
          });
        }
        expect(request.url.origin, pds.origin);
        if (request.method == 'GET') {
          if (request.url.queryParameters['collection'] == buildCollection) {
            expect(request.url.queryParameters['rkey'], key);
            return reply({
              'uri': releaseUri,
              'cid': releaseCid,
              'value': manifest,
            });
          }
          return listing == null
              ? reply({'error': 'RecordNotFound'}, status: 400)
              : reply(listing!);
        }
        writes++;
        final payload = object(jsonDecode(request.body));
        expect(payload['rkey'], game);
        expect(payload['swapRecord'], listing?['cid']);
        if (request.url.path.endsWith('putRecord')) {
          final value = object(payload['record']);
          expect(value['description'], 'Keep this field.');
          listing = {'uri': listingUri, 'cid': newCid, 'value': value};
          return reply({'uri': listingUri, 'cid': newCid});
        }
        expect(request.url.path.endsWith('deleteRecord'), isTrue);
        listing = null;
        return reply({});
      });
      addTearDown(client.close);
      final publisher = ReleasePublisher(
        ReleaseRepository(
          HubCredentials.delegated(did: did, pdsUrl: pds),
          client,
          client,
        ),
        gateway: gateway,
        client: client,
      );
      final draft = {
        'game': game,
        'release': key,
        'cid': releaseCid,
        'previous': listingCid,
      };
      await expectLater(
        publisher.promote(draft),
        throwsA(
          isA<PublishingException>().having(
            (error) => error.detail?['ref']['cid'],
            'blocked release',
            releaseCid,
          ),
        ),
      );
      expect(writes, 0);
      approved = true;
      expect((await publisher.promote(draft))['playUrl'], play);
      expect((await publisher.promote(draft))['cid'], newCid);
      expect(writes, 1);
      await expectLater(
        publisher.unpublish(game, listingCid),
        throwsA(isA<PublishingException>()),
      );
      expect(writes, 1);
      expect((await publisher.unpublish(game, newCid))['unpublished'], isTrue);
      expect(writes, 2);
    },
  );

  const owner = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
  const hosted = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
  const game = 'al5sejmco4lf3';
  final gateway = Uri.parse('https://games.example.com');

  Future<ReleaseBuild> buildWith(int size) async {
    final html = Uint8List.fromList(utf8.encode('<h1>Game</h1>'));
    final media = Uint8List(size);
    final config = utf8.encode(
      jsonEncode({
        'format': 1,
        'name': 'Fixture game',
        'services': [],
        'playerCollections': ['com.example.progress'],
      }),
    );
    return inspectRelease([
      ReleaseFile('devolve.json', config.length, () async => config),
      ReleaseFile('index.html', html.length, () async => html),
      ReleaseFile('movie.bin', media.length, () async => media),
      ReleaseFile('movie-copy.bin', media.length, () async => media),
    ], scanSecrets: false);
  }

  test('the Bluesky blob limit includes exactly 50 MiB', () async {
    final bytes = Uint8List(blueskyMaxBlobBytes);
    final build = await inspectRelease([
      ReleaseFile('index.html', 1, () async => Uint8List(1)),
      ReleaseFile('movie.bin', bytes.length, () async => bytes),
    ], scanSecrets: false);
    expect(build.report()['requiresLargeBlobPds'], isFalse);
  });

  for (final (large, secondary) in [
    (false, false),
    (true, true),
    (false, true),
  ]) {
    test(
      'publishes ${large ? 'large' : 'small'} files in ${secondary ? 'secondary' : 'primary'} storage',
      () async {
        final records = <String, Json>{};
        final uploads = <String>[];
        final imageUploads = <String>[];
        final repoDid = secondary ? hosted : owner;
        final buildHost = secondary ? 'pds.example.com' : 'one.bsky.network';
        final recordCid = 'bafyrei${'a' * 52}';
        final client = MockClient((request) async {
          http.Response reply(Json data, [int status = 200]) =>
              http.Response(jsonEncode(data), status);
          if (request.url.host == gateway.host) {
            return reply({'service': 'devolve-game-cdn', 'services': []});
          }
          final endpoint = request.url.path.split('.').last;
          if (endpoint == 'uploadBlob') {
            if (request.headers['content-type'] == 'image/jpeg') {
              expect(request.url.host, 'one.bsky.network');
              final cid = fileCid(request.bodyBytes);
              imageUploads.add(cid);
              return reply({
                'blob': HubImage(
                  request.bodyBytes,
                  mimeType: 'image/jpeg',
                ).descriptor(cid),
              });
            }
            expect(request.url.host, buildHost);
            final bytes = request.bodyBytes;
            uploads.add(fileCid(bytes));
            return reply({
              'blob': {
                r'$type': 'blob',
                'size': bytes.length,
                'mimeType': 'application/octet-stream',
                'ref': {r'$link': uploads.last},
              },
            });
          }
          final query = request.method == 'GET'
              ? request.url.queryParameters
              : object(jsonDecode(request.body));
          final uri =
              'at://${query['repo']}/${query['collection']}/${query['rkey']}';
          if (endpoint == 'getRecord') {
            final row = records[uri];
            return row == null
                ? reply({'error': 'RecordNotFound'}, 400)
                : reply(row);
          }
          expect(endpoint, 'createRecord');
          final record = object(query['record']);
          final did = query['repo'];
          if (query['collection'] == buildCollection) {
            expect(did, repoDid);
            expect(request.url.host, buildHost);
            expect(record['files'], hasLength(3));
            expect(record['playerCollections'], ['com.example.progress']);
            expect(record['name'], 'Fixture game');
          } else {
            expect(did, owner);
            expect(request.url.host, 'one.bsky.network');
            expect(record['build']['uri'], startsWith('at://$repoDid/'));
            expect(record['build']['cid'], recordCid);
          }
          records[uri] = {'uri': uri, 'cid': recordCid, 'value': record};
          return reply({'uri': uri, 'cid': recordCid});
        });
        addTearDown(client.close);
        ReleaseRepository repo(String did, String host) => ReleaseRepository(
          HubCredentials.delegated(did: did, pdsUrl: Uri.https(host)),
          client,
          client,
        );
        final catalog = repo(owner, 'one.bsky.network');
        final direct = ReleasePublisher(
          catalog,
          gateway: gateway,
          client: client,
        );
        final build = await buildWith(large ? blueskyMaxBlobBytes + 1 : 4);
        expect(build.report()['requiresLargeBlobPds'], large);
        if (large) {
          expect(build.largeFiles, ['movie-copy.bin', 'movie.bin']);
          await expectLater(
            direct.preview(build, game, null, (_) {}),
            throwsA(
              isA<BlobLimitException>().having(
                (e) => e.message,
                'message',
                contains('--upload-bundle-to'),
              ),
            ),
          );
          expect(uploads, isEmpty);
        }
        final selected = secondary ? repo(hosted, buildHost) : catalog;
        final publisher = ReleasePublisher(
          catalog,
          buildRepo: selected,
          gateway: gateway,
          client: client,
        );
        final preview = await publisher.preview(
          build,
          game,
          null,
          (_) {},
          destination: selected,
        );
        final ref = object(preview['ref']);
        expect(preview['preview'], contains(repoDid.substring(8)));
        expect(uploads, hasLength(2));
        await publisher.preview(
          build,
          game,
          ref,
          (_) {},
          destination: selected,
        );
        expect(uploads, hasLength(2));

        final draft = {
          'game': game,
          'release': preview['release'],
          'cid': ref['cid'],
          'build_did': repoDid,
        };
        const shots = [
          HubImage([3], mimeType: 'image/jpeg'),
          HubImage([1], mimeType: 'image/jpeg'),
        ];
        final includeShots = secondary && !large;
        if (includeShots) {
          await expectLater(
            publisher.promote(
              draft,
              listing: const ReleaseListingManifest(
                name: 'Test game',
                screenshots: [],
              ),
              capturedScreenshots: shots,
            ),
            throwsA(isA<PublishingException>()),
          );
          expect(imageUploads, isEmpty);
        }
        final published = await publisher.promote(
          draft,
          listing: const ReleaseListingManifest(name: 'Test game'),
          capturedScreenshots: includeShots ? shots : const [],
        );
        final value = records[published['uri']]!['value'];
        expect(value['build'], ref);
        expect(uploads, hasLength(2));
        if (includeShots) {
          expect(imageUploads, shots.map((shot) => fileCid(shot.bytes)));
          expect(value['screenshots'], [
            for (final shot in shots) shot.descriptor(fileCid(shot.bytes)),
          ]);
          final retried = await publisher.promote(
            draft,
            listing: const ReleaseListingManifest(name: 'Test game'),
            capturedScreenshots: shots,
          );
          expect(retried['cid'], published['cid']);
          await expectLater(
            publisher.promote(
              draft,
              listing: const ReleaseListingManifest(name: 'Test game'),
              capturedScreenshots: shots.reversed.toList(),
            ),
            throwsA(isA<PublishingException>()),
          );
          // A new preview against a listing with a gallery must not overwrite it.
          await expectLater(
            publisher.promote(
              {...draft, 'previous': published['cid']},
              listing: const ReleaseListingManifest(name: 'Test game'),
              capturedScreenshots: shots,
            ),
            throwsA(isA<PublishingException>()),
          );
          expect(imageUploads, hasLength(2));
        } else {
          expect(value['screenshots'], isNull);
          expect(imageUploads, isEmpty);
        }
        expect(published['uri'], 'at://$owner/$catalogCollection/$game');
        expect(
          published['playUrl'],
          gameUrl(gateway, 'g', owner, game).toString(),
        );
      },
    );
  }

  for (final (status, body) in [
    (413, 'Payload Too Large'),
    (400, '{"error":"BlobTooLarge"}'),
  ]) {
    test('PDS blob limit error $status suggests hosted storage', () async {
      final client = MockClient((request) async {
        if (request.url.host == gateway.host) {
          return http.Response(
            '{"service":"devolve-game-cdn","services":[]}',
            200,
          );
        }
        expect(request.url.path, '/xrpc/com.atproto.repo.uploadBlob');
        return http.Response(body, status);
      });
      addTearDown(client.close);
      final publisher = ReleasePublisher(
        ReleaseRepository(
          HubCredentials.delegated(
            did: owner,
            pdsUrl: Uri.https('custom.example.com'),
          ),
          client,
          client,
        ),
        gateway: gateway,
        client: client,
      );
      await expectLater(
        publisher.preview(await buildWith(4), game, null, (_) {}),
        throwsA(
          isA<BlobLimitException>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('--upload-bundle-to'),
              contains('PDS_BLOB_UPLOAD_LIMIT'),
            ),
          ),
        ),
      );
    });
  }
}
