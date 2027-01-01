import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_atproto/devolve_atproto.dart' show fileCid;
import 'package:devolve_core/devolve_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  group('migrateGuestRecords', () {
    test('copies paged records and deduplicates blobs', () async {
      final uploadedBlobs = <({String mime, List<int> bytes})>[];
      final written = <Map<String, dynamic>>[];
      final deleted = <Map<String, dynamic>>[];

      final mock = MockClient((request) async {
        final path = request.url.path;
        if (request.url.host == 'pds.devolve.gg') {
          if (path == '/xrpc/com.atproto.repo.listRecords') {
            final col = request.url.queryParameters['collection'];
            final cursor = request.url.queryParameters['cursor'];
            if (col == 'gg.devolve.game.assetSet' && cursor == null) {
              return http.Response(
                jsonEncode({
                  'cursor': 'page2',
                  'records': [
                    {
                      'uri':
                          'at://did:plc:guest/gg.devolve.game.assetSet/rkey1',
                      'value': {
                        'name': 'Marble Chess',
                        'icon': {
                          r'$type': 'blob',
                          'ref': {
                            r'$link': fileCid([1, 2, 3, 4]),
                          },
                          'mimeType': 'image/svg+xml',
                        },
                      },
                    },
                  ],
                }),
                200,
              );
            }
            if (col == 'gg.devolve.game.assetSet' && cursor == 'page2') {
              return http.Response(
                jsonEncode({
                  'records': [
                    {
                      'uri':
                          'at://did:plc:guest/gg.devolve.game.assetSet/rkey2',
                      'value': {
                        'name': 'Marble Chess Alt',
                        // Same blob CID as rkey1 — should only upload once!
                        'icon': {
                          r'$type': 'blob',
                          'ref': {
                            r'$link': fileCid([1, 2, 3, 4]),
                          },
                          'mimeType': 'image/svg+xml',
                        },
                      },
                    },
                  ],
                }),
                200,
              );
            }
            return http.Response(jsonEncode({'records': []}), 200);
          }
          if (path == '/xrpc/com.atproto.sync.getBlob') {
            return http.Response.bytes(Uint8List.fromList([1, 2, 3, 4]), 200);
          }
          if (path == '/xrpc/com.atproto.repo.deleteRecord') {
            deleted.add(jsonDecode(request.body) as Map<String, dynamic>);
            return http.Response('{}', 200);
          }
        }
        if (request.url.host == 'bsky.social') {
          if (path == '/xrpc/com.atproto.repo.uploadBlob') {
            uploadedBlobs.add((
              mime: request.headers['content-type'] ?? '',
              bytes: request.bodyBytes,
            ));
            expect(request.followRedirects, isFalse);
            expect(request.headers['authorization'], 'DPoP alice-token');
            return http.Response(
              jsonEncode({
                'blob': {
                  r'$type': 'blob',
                  'ref': {r'$link': fileCid(request.bodyBytes)},
                  'mimeType': 'image/svg+xml',
                  'size': request.bodyBytes.length,
                },
              }),
              200,
            );
          }
          if (path == '/xrpc/com.atproto.repo.putRecord') {
            written.add(jsonDecode(request.body) as Map<String, dynamic>);
            return http.Response('{}', 200);
          }
        }
        return http.Response('not found', 404);
      });

      final result = await migrateGuestRecords(
        source: PdsEndpoint(
          pdsUrl: Uri.parse('https://pds.devolve.gg'),
          did: 'did:plc:guest',
          accessToken: 'guest-jwt',
        ),
        target: PdsEndpoint(
          pdsUrl: Uri.parse('https://bsky.social'),
          did: 'did:plc:alice',
          authHeaders: (method, url) async => {
            'Authorization': 'DPoP alice-token',
            'DPoP': 'proof-$method',
          },
        ),
        httpClient: mock,
      );

      expect(result.migratedRecords, 2);
      expect(result.migratedBlobs, 1);
      expect(result.deletedSourceRecords, 2);
      expect(uploadedBlobs.length, 1);
      expect(uploadedBlobs.single.mime, 'image/svg+xml');
      expect(written.map((w) => w['rkey']), ['rkey1', 'rkey2']);
      expect(written.every((w) => w['repo'] == 'did:plc:alice'), isTrue);
      expect(deleted.map((d) => d['rkey']), ['rkey1', 'rkey2']);
    });

    test('keeps the source if a write fails', () async {
      final deleted = <Map<String, dynamic>>[];
      var puts = 0;

      final mock = MockClient((request) async {
        final path = request.url.path;
        if (path == '/xrpc/com.atproto.repo.listRecords') {
          return http.Response(
            jsonEncode({
              'records': [
                {
                  'uri': 'at://did:plc:guest/gg.devolve.game.activity/a1',
                  'value': {'title': 'Win 1'},
                },
                {
                  'uri': 'at://did:plc:guest/gg.devolve.game.activity/a2',
                  'value': {'title': 'Win 2'},
                },
              ],
            }),
            200,
          );
        }
        if (path == '/xrpc/com.atproto.repo.putRecord') {
          puts++;
          return puts == 1
              ? http.Response('{}', 200)
              : http.Response('upstream error', 502);
        }
        if (path == '/xrpc/com.atproto.repo.deleteRecord') {
          deleted.add(jsonDecode(request.body) as Map<String, dynamic>);
          return http.Response('{}', 200);
        }
        return http.Response('not found', 404);
      });

      await expectLater(
        () => migrateGuestRecords(
          source: PdsEndpoint(
            pdsUrl: Uri.parse('https://pds.devolve.gg'),
            did: 'did:plc:guest',
            accessToken: 'guest-jwt',
          ),
          target: PdsEndpoint(
            pdsUrl: Uri.parse('https://bsky.social'),
            did: 'did:plc:alice',
            accessToken: 'alice-jwt',
          ),
          collections: const ['gg.devolve.game.activity'],
          httpClient: mock,
        ),
        throwsA(isA<GuestMigrationException>()),
      );
      expect(deleted, isEmpty);
    });
  });
}
