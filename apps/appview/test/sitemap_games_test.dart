import 'dart:convert';
import 'dart:io';

import 'package:devolve_node/src/hub/hub_api.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  test('GET and HEAD /sitemap-games.xml list public games, disambiguate duplicate slugs, and exclude hidden/blocked/deleted games', () async {
    final db = sqlite3.openInMemory();
    addTearDown(db.dispose);

    const blockedDid = 'did:plc:blocked0000000000000000';
    const aliceDid = 'did:plc:alice000000000000000000';
    const bobDid = 'did:plc:bob00000000000000000000';
    const blockedGameUri = 'at://$bobDid/$catalogCollection/3k2ablocked01';

    final directory = GameDirectory(
      db,
      source: 'https://pds.example.com',
      blockedDids: {blockedDid},
      blockedGames: {blockedGameUri},
    );

    void seedGame({
      required String did,
      required String rkey,
      required String name,
      required String updatedAt,
      bool gone = false,
      bool hidden = false,
    }) {
      final uri = 'at://$did/$catalogCollection/$rkey';
      final slug = slugifyGameName(name);
      db.execute(
        '''
        INSERT INTO hub_games
          (did, rkey, uri, cid, record, slug, icon_cid, source, updated_at, indexed_at, gone)
        VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, ?, ?)
        ''',
        [
          did,
          rkey,
          uri,
          'bafyrei${'a' * 52}',
          jsonEncode({r'$type': catalogCollection, 'name': name}),
          slug,
          'https://pds.example.com',
          updatedAt,
          updatedAt,
          gone ? 1 : 0,
        ],
      );
      if (hidden) {
        db.execute(
          'INSERT INTO feed_curation (game_uri, hidden, boost, updated_at) VALUES (?, 1, 0, ?)',
          [uri, updatedAt],
        );
      }
    }

    // Two games by Alice sharing the same slug -> both disambiguated with --<rkey>
    seedGame(
      did: aliceDid,
      rkey: '3k2achess0001',
      name: 'Sky Chess',
      updatedAt: '2026-12-14T10:00:00Z',
    );
    seedGame(
      did: aliceDid,
      rkey: '3k2achess0002',
      name: 'Sky Chess!',
      updatedAt: '2026-12-15T12:00:00Z',
    );
    // Unique game by Bob
    seedGame(
      did: bobDid,
      rkey: '3k2acourt0001',
      name: 'Starfall Courtyard',
      updatedAt: '2026-12-13T08:00:00Z',
    );
    // Should be excluded: deleted, curated-hidden, blocked game, blocked DID
    seedGame(
      did: bobDid,
      rkey: '3k2agone00001',
      name: 'Gone Game',
      updatedAt: '2026-12-15T00:00:00Z',
      gone: true,
    );
    seedGame(
      did: bobDid,
      rkey: '3k2ahidden001',
      name: 'Hidden Game',
      updatedAt: '2026-12-15T00:00:00Z',
      hidden: true,
    );
    seedGame(
      did: bobDid,
      rkey: '3k2ablocked01',
      name: 'Blocked Game',
      updatedAt: '2026-12-15T00:00:00Z',
    );
    seedGame(
      did: blockedDid,
      rkey: '3k2abaddev001',
      name: 'Blocked Dev Game',
      updatedAt: '2026-12-15T00:00:00Z',
    );

    final api = HubApi(
      directory: directory,
      siteUrl: Uri.parse('https://hub.example.com'),
    );
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      final handled = await api.handle(req);
      if (!handled) {
        req.response.statusCode = 404;
        await req.response.close();
      }
    });

    final client = HttpClient();
    addTearDown(() => client.close(force: true));

    // GET /sitemap-games.xml
    final getReq = await client.getUrl(
      Uri.parse('http://127.0.0.1:${server.port}/sitemap-games.xml'),
    );
    final getRes = await getReq.close();
    final xml = await utf8.decoder.bind(getRes).join();

    expect(getRes.statusCode, 200);
    expect(getRes.headers.contentType?.mimeType, 'application/xml');
    expect(getRes.headers.value('cache-control'), 'public, max-age=300');
    expect(xml, startsWith('<?xml version="1.0" encoding="UTF-8"?>'));
    expect(
      xml,
      contains(
        '<loc>https://hub.example.com/play/${Uri.encodeComponent(aliceDid)}/sky-chess--3k2achess0002</loc>',
      ),
    );
    expect(
      xml,
      contains(
        '<loc>https://hub.example.com/play/${Uri.encodeComponent(aliceDid)}/sky-chess--3k2achess0001</loc>',
      ),
    );
    expect(
      xml,
      contains(
        '<loc>https://hub.example.com/play/${Uri.encodeComponent(bobDid)}/starfall-courtyard</loc>',
      ),
    );
    expect(xml, contains('<lastmod>2026-12-15</lastmod>'));
    expect(xml, contains('<lastmod>2026-12-13</lastmod>'));
    expect(xml, isNot(contains('gone-game')));
    expect(xml, isNot(contains('hidden-game')));
    expect(xml, isNot(contains('blocked-game')));
    expect(xml, isNot(contains('blocked-dev-game')));

    // HEAD /sitemap-games.xml
    final headReq = await client.openUrl(
      'HEAD',
      Uri.parse('http://127.0.0.1:${server.port}/sitemap-games.xml'),
    );
    final headRes = await headReq.close();
    final headBody = await utf8.decoder.bind(headRes).join();
    expect(headRes.statusCode, 200);
    expect(headRes.headers.contentType?.mimeType, 'application/xml');
    expect(headBody, isEmpty);
  });
}
