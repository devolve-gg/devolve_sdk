// The games hub on the node: the firehose decoder, the directory index over
// commits, its HTTP surface, and worlds tagged with a game.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_node/devolve_node.dart';
import 'package:devolve_node/src/hub/play_cache.dart';
import 'package:devolve_node/src/policy_store.dart' show initializePolicy;
import 'package:devolve_worlds/devolve_worlds.dart';
import 'package:multiformats/multiformats.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

/// The relay template's config (control_plane_api.md → relay).
Json relayJson({int capacity = 8}) => {
  'version': 1,
  'template': 'relay',
  'capacity': capacity,
  'maxRows': 64,
  'totalBytes': 32768,
  'playerKeys': {
    'pose': {'maxBytes': 256, 'publishesPerSecond': 10},
  },
  'worldKeys': {
    'phase': {'maxBytes': 64, 'publishesPerSecond': 1},
  },
};

// ---- firehose frames -------------------------------------------------------

/// A `#commit` frame as a PDS sends it: header map, message, blocks.
Uint8List commitFrame({
  required int seq,
  required String repo,
  required List<Json> ops,
  Map<String, Json> blocks = const {},
  String time = '2026-12-03T10:00:00.000Z',
}) {
  // A CAR v1 file: varint-prefixed header, then varint(cid + block) entries.
  final blockBytes = BytesBuilder();
  final commitCid = _recordCid({'roots': 'placeholder'});
  final carHeader = dagCborEncode({
    'roots': [
      {r'$link': commitCid},
    ],
    'version': 1,
  });
  blockBytes.add(_varint(carHeader.length));
  blockBytes.add(carHeader);
  for (final entry in blocks.entries) {
    // Raw CID bytes (the multibase prefix CID.bytes carries is not used).
    final all = CID.parse(entry.key).bytes;
    final cidBytes = all.first == 0 ? all.sublist(1) : all;
    final body = dagCborEncode(entry.value);
    blockBytes.add(_varint(cidBytes.length + body.length));
    blockBytes.add(cidBytes);
    blockBytes.add(body);
  }
  final message = dagCborEncode({
    'ops': ops,
    'seq': seq,
    'repo': repo,
    'time': time,
    'blobs': <String>[],
    'blocks': blockBytes.takeBytes(),
    'prev': null,
    'commit': 'bafyreicommit',
  });
  final header = dagCborEncode({'t': '#commit', 'op': 1});
  return Uint8List.fromList([...header, ...message]);
}

List<int> _varint(int value) {
  final out = <int>[];
  var rest = value;
  while (true) {
    final byte = rest & 0x7f;
    rest >>= 7;
    if (rest == 0) {
      out.add(byte);
      return out;
    }
    out.add(byte | 0x80);
  }
}

String _recordCid(Json value) =>
    CID.createFromBytes(dagCborEncode(value), Multicodec.dagCbor).toString();

Json listing(String name, {List<String> tags = const []}) => {
  r'$type': catalogCollection,
  'name': name,
  'tagline': '$name, in two minutes.',
  'playUrl': 'https://play.example/${name.toLowerCase()}',
  if (tags.isNotEmpty) 'tags': tags,
  'updatedAt': '2026-12-03T09:00:00.000Z',
};

class RecordingSink implements FirehoseSink {
  final commits = <FirehoseCommit>[];
  int? saved;
  @override
  Future<void> onCommit(FirehoseCommit commit) async => commits.add(commit);
  @override
  int? cursor() => saved;
  @override
  Future<void> saveCursor(int seq) async => saved = seq;
}

void main() {
  group('DAG-CBOR', () {
    test('decodes what the SDK encoder writes', () {
      final cid = CID.createFromBytes(utf8.encode('x'), Multicodec.dagCbor);
      final value = <String, dynamic>{
        'text': 'héllo',
        'uint': 123456789012,
        'neg': -42,
        'list': [
          1,
          true,
          null,
          'a',
          [2, 3],
        ],
        'link': {'/': cid.toString()},
        'nested': {r'$type': 'x.y.z', 'n': 0},
      };
      final decoded = dagCborDecode(dagCborEncode(value));
      expect(decoded, {
        'text': 'héllo',
        'uint': 123456789012,
        'neg': -42,
        'list': [
          1,
          true,
          null,
          'a',
          [2, 3],
        ],
        'link': {'/': cid.toString()},
        'nested': {r'$type': 'x.y.z', 'n': 0},
      });
      expect(
        () => dagCborDecode(Uint8List.fromList([0x1f, 0x1f, 0xff])),
        throwsFormatException,
      );
      expect(
        () => dagCborDecode(Uint8List.fromList([0x18])),
        throwsFormatException,
      );
    });
  });

  group('FirehoseConsumer', () {
    test('delivers decoded commits and keeps the cursor', () async {
      final record = listing('Rocket League of Zombies', tags: ['action']);
      final cid = _recordCid(record);
      final frame = commitFrame(
        seq: 7,
        repo: 'did:plc:dev',
        ops: [
          {
            'action': 'create',
            'path': '$catalogCollection/3kzaaaaaaaaaa',
            'cid': {r'$link': cid}, // the wire carries a CID as a tag-42 link
          },
          {'action': 'delete', 'path': '$catalogCollection/3kzbbbbbbbbbb'},
          {'action': 'create', 'path': 'app.bsky.feed.post/3kzother'},
        ],
        blocks: {cid: record},
      );
      final identityFrame = Uint8List.fromList([
        ...dagCborEncode({'t': '#identity', 'op': 1}),
        ...dagCborEncode({
          'did': 'did:plc:dev',
          'handle': 'new.example',
          'seq': 6,
        }),
      ]);
      final identities = <(String, String?)>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final sockets = <WebSocket>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        expect(request.uri.queryParameters['cursor'], '3');
        socket.add(dagCborEncode({'t': '!info', 'op': 1, 'message': 'hello'}));
        socket.add(identityFrame);
        socket.add(frame);
      });
      final sink = RecordingSink()..saved = 3;
      final consumer = FirehoseConsumer(
        endpoint: Uri.parse(
          'http://127.0.0.1:${server.port}/xrpc/com.atproto.sync.subscribeRepos',
        ).replace(scheme: 'ws'),
        sink: sink,
        onIdentity: (did, handle) => identities.add((did, handle)),
      );
      consumer.start();
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (sink.commits.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await consumer.stop();
      for (final socket in sockets) {
        await socket.close();
      }
      final commit = sink.commits.single;
      expect(commit.seq, 7);
      expect(commit.repo, 'did:plc:dev');
      expect(commit.ops, hasLength(3), reason: 'every op with action and path');
      final create = commit.ops.first;
      expect(create.collection, catalogCollection);
      expect(create.rkey, '3kzaaaaaaaaaa');
      expect(create.record?['name'], 'Rocket League of Zombies');
      expect(commit.ops[1].action, 'delete');
      expect(commit.ops[1].record, isNull);
      expect(commit.ops[2].collection, 'app.bsky.feed.post');
      expect(identities, [('did:plc:dev', 'new.example')]);
      expect(sink.saved, 7);
      expect(consumer.delivered, 1);
    });
  });

  group('GameDirectory', () {
    late Database db;
    late GameDirectory directory;
    final now = DateTime.utc(2026, 12, 3, 12);
    setUp(() {
      db = sqlite3.openInMemory();
      directory = GameDirectory(db, source: 'http://pds.test', now: () => now);
    });
    tearDown(() => db.dispose());

    Future<void> apply(
      int seq,
      List<Json> ops, {
      Map<String, Json> blocks = const {},
      String repo = 'did:plc:dev',
    }) => directory.onCommit(
      FirehoseCommit(
        seq: seq,
        repo: repo,
        time: now,
        ops: [
          for (final op in ops)
            FirehoseOp(
              action: op['action'],
              path: op['path'],
              cid: op['cid'],
              record: op['record'] ?? blocks[op['cid']],
            ),
        ],
      ),
    );

    test('world updates cannot leave a stale public listing', () async {
      const game = '3kzaaaaaaaaaa';
      const key = '3kzbbbbbbbbbb';
      final row = listing('Test');
      await apply(1, [
        {
          'action': 'create',
          'path': '$catalogCollection/$game',
          'cid': _recordCid(row),
          'record': row,
        },
      ]);
      final world = WorldRecordData(
        gameUri: 'at://did:plc:dev/$catalogCollection/$game',
        capacity: 4,
        listed: true,
        hosting: WorldHosting.publisher,
        createdAt: now,
      ).toJson();
      var seq = 1;
      Future<void> write(Json value) => apply(++seq, [
        {
          'action': 'update',
          'path': '$worldCollection/$key',
          'cid': _recordCid(value),
          'record': value,
        },
      ]);
      await write(world);
      expect(directory.sessions().single['hosting'], 'publisher');
      expect(directory.sessions().single['listed'], isTrue);
      expect(directory.sessions().single.containsKey('expiresAt'), isFalse);
      await write({...world, 'status': 'paused'});
      expect(directory.sessions(), isEmpty);
      expect(
        directory.sessions(status: WorldStatus.paused).single['status'],
        'paused',
      );
      for (final update in <Json>[
        {'listed': false},
        {
          'listed': false,
          'allowedDids': ['did:plc:friend'],
        },
        {'listed': 'yes'},
        {'hosting': 'unsupported'},
        {'status': 'expired'},
        {'expiresAt': now.subtract(const Duration(seconds: 1)).toIso8601String()},
      ]) {
        await write(world);
        expect(directory.sessions(), hasLength(1));
        await write({...world, ...update});
        expect(directory.sessions(status: null), isEmpty, reason: '$update');
      }
      await write({...world, 'listed': false});
      expect(
        db.select('SELECT listed FROM hub_sessions').single['listed'],
        0,
      );
      await write({...world}..remove('hosting'));
      expect(directory.sessions().single.containsKey('hosting'), isFalse);
      // An existing installation may have indexed worlds before hosting existed.
      db.execute('ALTER TABLE hub_sessions DROP COLUMN hosting');
      directory = GameDirectory(db, now: () => now);
      expect(directory.sessions().single.containsKey('hosting'), isFalse);
      await write({...world, 'hosting': 'player'});
      expect(directory.sessions().single['hosting'], 'player');
    });

    test(
      'friendly slugs survive migration, collisions, renames and deletion',
      () async {
        const did = 'did:plc:dev',
            first = '3kzaaaaaaaaaa',
            other = '3kzbbbbbbbbbb';
        Future<void> write(String key, String name) {
          final row = listing(name);
          return apply(1, [
            {
              'action': 'update',
              'path': '$catalogCollection/$key',
              'cid': _recordCid(row),
              'record': row,
            },
          ]);
        }

        await write(first, 'Café');
        db.execute('DROP INDEX hub_games_slug');
        db.execute('ALTER TABLE hub_games DROP COLUMN slug');
        directory = GameDirectory(db);
        expect(directory.resolveGame(did, 'cafe')?.game.rkey, first);
        await write(other, 'Cafe');
        expect(directory.resolveGame(did, 'cafe')?.unique, false);
        expect(directory.resolveGame(did, 'cafe--$first')?.game.rkey, first);
        await write(first, 'Moon');
        expect(directory.resolveGame(did, 'cafe')?.unique, true);
        expect(directory.resolveGame(did, 'moon')?.game.rkey, first);
        await apply(2, [
          {'action': 'delete', 'path': '$catalogCollection/$first'},
        ]);
        expect(directory.resolveGame(did, 'moon'), isNull);
      },
    );

    test(
      'catalog records are mirrored, tagged, updated in place and tombstoned',
      () async {
        final first = listing(
          'Rocket League of Zombies',
          tags: ['action', '2v2'],
        );
        final firstCid = _recordCid(first);
        await apply(
          1,
          [
            {
              'action': 'create',
              'path': '$catalogCollection/3kzaaaaaaaaaa',
              'cid': firstCid,
            },
          ],
          blocks: {firstCid: first},
        );
        var page = directory.games();
        expect(page.games.single.name, 'Rocket League of Zombies');
        expect(page.games.single.source, 'http://pds.test');
        expect(page.games.single.toJson()['iconUrl'], isNull);
        expect(directory.game('did:plc:dev', '3kzaaaaaaaaaa')?.cid, firstCid);
        expect(directory.games(tag: '2v2').games, hasLength(1));
        expect(directory.games(tag: 'coop').games, isEmpty);

        // A second game by another developer; pages of one; newest first.
        final second = listing('Harbour Lights Chess', tags: ['chess']);
        final secondCid = _recordCid(second);
        await apply(
          2,
          [
            {
              'action': 'create',
              'path': '$catalogCollection/3kzcccccccccc',
              'cid': secondCid,
            },
          ],
          blocks: {secondCid: second},
          repo: 'did:plc:other',
        );
        page = directory.games(limit: 1);
        expect(page.games.single.name, 'Harbour Lights Chess');
        expect(page.cursor, isNotNull);
        final next = directory.games(limit: 1, cursor: page.cursor);
        expect(next.games.single.name, 'Rocket League of Zombies');
        expect(next.cursor, isNull);

        // An icon blob appears as a URL on the record's PDS.
        final withIcon = {
          ...first,
          'name': 'Rocket League of Zombies',
          'icon': {
            r'$type': 'blob',
            'ref': {r'$link': 'bafkrei${'a' * 52}'},
            'mimeType': 'image/png',
            'size': 1234,
          },
        };
        final withIconCid = _recordCid(withIcon);
        await apply(
          3,
          [
            {
              'action': 'update',
              'path': '$catalogCollection/3kzaaaaaaaaaa',
              'cid': withIconCid,
            },
          ],
          blocks: {withIconCid: withIcon},
        );
        final updated = directory.game('did:plc:dev', '3kzaaaaaaaaaa')!;
        expect(updated.cid, withIconCid);
        expect(
          updated.toJson()['iconUrl'],
          'http://pds.test/xrpc/com.atproto.sync.getBlob?did=did%3Aplc%3Adev&cid=bafkrei${'a' * 52}',
        );
        expect(
          directory.counts().listed,
          2,
          reason: 'updated in place, not a second row',
        );

        // Deleting the record tombstones it; re-publishing revives it.
        await apply(4, [
          {'action': 'delete', 'path': '$catalogCollection/3kzaaaaaaaaaa'},
        ]);
        expect(directory.game('did:plc:dev', '3kzaaaaaaaaaa'), isNull);
        expect(directory.tombstoned('did:plc:dev', '3kzaaaaaaaaaa'), isTrue);
        expect(directory.games().games.map((g) => g.name), [
          'Harbour Lights Chess',
        ]);
        expect(directory.counts(), (listed: 1, gone: 1, activity: 4));
        await apply(
          5,
          [
            {
              'action': 'create',
              'path': '$catalogCollection/3kzaaaaaaaaaa',
              'cid': firstCid,
            },
          ],
          blocks: {firstCid: first},
        );
        expect(
          directory.game('did:plc:dev', '3kzaaaaaaaaaa')?.name,
          'Rocket League of Zombies',
        );
        expect(directory.tombstoned('did:plc:dev', '3kzaaaaaaaaaa'), isFalse);
        // A second delete of a gone game is a no-op (no second activity row).
        await apply(6, [
          {'action': 'delete', 'path': '$catalogCollection/3kzaaaaaaaaaa'},
        ]);
        await apply(6, [
          {'action': 'delete', 'path': '$catalogCollection/3kzaaaaaaaaaa'},
        ]);
        // (the first of the two seq-6 deletes unpublishes the revived row;
        // the second finds it gone and does nothing)
        expect(directory.counts(), (listed: 1, gone: 1, activity: 6));
      },
    );

    test('activity envelopes appear in the shared feed', () async {
      final gameUri = 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa';
      final indexedGames = sqlite3.openInMemory();
      addTearDown(indexedGames.dispose);
      directory = GameDirectory(
        indexedGames,
        authorityDid: (game) async => game.uri == gameUri ? 'did:plc:authority' : null,
      );
      final event = ActivityEvent(
        gameUri: gameUri,
        gameCid: 'bafyreigame',
        kind: 'result',
        title: 'Ada beat Grace in two',
        detail: '34 moves',
        players: const ['did:plc:ada', 'did:plc:grace'],
        at: DateTime.utc(2026, 12, 3, 11),
      ).toRecord();
      final eventCid = _recordCid(event);
      await apply(
        1,
        [
          {
            'action': 'create',
            'path': '$activityCollection/3kzcevent0001',
            'cid': eventCid,
          },
        ],
        blocks: {eventCid: event},
        repo: 'did:plc:dev',
      );
      final feed = directory.activity();
      expect(feed.items.map((i) => i['kind']), ['result']);
      expect(feed.items.last['title'], 'Ada beat Grace in two');
      expect(feed.items.last['players'], ['did:plc:ada', 'did:plc:grace']);

      final record = listing('Alpha');
      final catalogCid = _recordCid(record);
      await apply(
        2,
        [
          {'action': 'create', 'path': '$catalogCollection/3kzaaaaaaaaaa', 'cid': catalogCid},
        ],
        blocks: {catalogCid: record},
        repo: 'did:plc:dev',
      );
      await apply(
        3,
        [
          {'action': 'create', 'path': '$activityCollection/3kzcevent0003', 'cid': eventCid},
        ],
        blocks: {eventCid: event},
        repo: 'did:plc:authority',
      );
      final count = directory.activity().items.length;
      expect(directory.activity().items.firstWhere(
        (item) => (item['uri'] as String).startsWith('at://did:plc:authority/'),
      )['kind'], 'result');

      // Spoofed activity from an unrelated repo targeting did:plc:dev's game is ignored.
      await apply(
        4,
        [
          {
            'action': 'create',
            'path': '$activityCollection/3kzcevent0002',
            'cid': eventCid,
          },
        ],
        blocks: {eventCid: event},
        repo: 'did:plc:spoof',
      );
      expect(directory.activity().items.length, count);
    });

    test('a record that does not fit the lexicon is never indexed', () async {
      final bad = {...listing('Broken'), 'playUrl': 'javascript:alert(1)'};
      final cid = _recordCid(bad);
      await apply(
        1,
        [
          {
            'action': 'create',
            'path': '$catalogCollection/3kzaaaaaaaaaa',
            'cid': cid,
          },
        ],
        blocks: {cid: bad},
      );
      expect(directory.games().games, isEmpty);
      expect(directory.counts().activity, 0);
    });

    test('the cursor is kept per source', () async {
      expect(directory.cursor(), isNull);
      await directory.saveCursor(42);
      expect(directory.cursor(), 42);
      expect(GameDirectory(db, source: 'http://other.test').cursor(), isNull);
    });
  });

  group('HubApi', () {
    late Database db;
    late GameDirectory directory;
    late HubApi api;
    late HttpServer server;
    setUp(() async {
      db = sqlite3.openInMemory();
      directory = GameDirectory(db, source: 'http://pds.test');
      initializePolicy(db);
      api = HubApi(
        playCache: PlayCacheInvalidator(db, db, (_) async {}),
        directory: directory,
        docsUrl: 'https://docs.test/games-hub/',
        resolveHandle: (handle) async =>
            handle == 'indie.example' ? 'did:plc:dev' : null,
      );
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (!await api.handle(request)) {
          request.response.statusCode = 404;
          await request.response.close();
        }
      });
    });
    tearDown(() async {
      await server.close(force: true);
      db.dispose();
    });
    final record = listing('Rocket League of Zombies', tags: ['action']);
    Future<void> publish() async {
      final cid = _recordCid(record);
      await directory.onCommit(
        FirehoseCommit(
          seq: 1,
          repo: 'did:plc:dev',
          time: DateTime.utc(2026, 12, 3),
          ops: [
            FirehoseOp(
              action: 'create',
              path: '$catalogCollection/3kzaaaaaaaaaa',
              cid: cid,
              record: record,
            ),
          ],
        ),
      );
    }

    test(
      'world discovery serves /v1/worlds and /v1/sessions with status and ownerDid filters',
      () async {
        await publish();
        final now = DateTime.now().toUtc();
        final world = WorldRecordData(
          gameUri: 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa',
          capacity: 4,
          listed: true,
          hosting: WorldHosting.managed,
          status: WorldStatus.paused,
          createdAt: now,
          expiresAt: now.add(const Duration(hours: 1)),
        ).toJson();
        await directory.onCommit(
          FirehoseCommit(
            seq: 2,
            repo: 'did:plc:player',
            time: now,
            ops: [
              FirehoseOp(
                action: 'create',
                path: '$worldCollection/official-lobby.v1',
                cid: _recordCid(world),
                record: world,
              ),
            ],
          ),
        );
        final client = HttpClient();
        addTearDown(client.close);
        Future<Json> get(String endpoint, String path, {int expected = 200}) async {
          final request = await client.getUrl(
            Uri.parse('http://127.0.0.1:${server.port}$endpoint$path'),
          );
          final response = await request.close();
          expect(response.statusCode, expected);
          return jsonDecode(await utf8.decoder.bind(response).join()) as Json;
        }

        for (final endpoint in ['/v1/worlds', '/v1/sessions']) {
          expect((await get(endpoint, ''))['items'], isEmpty);
          for (final query in [
            '?status=paused',
            '?status=all',
            '?status=paused&ownerDid=did:plc:player',
          ]) {
            final result = (await get(endpoint, query))['items'].single;
            expect(result['rkey'], 'official-lobby.v1');
            expect(result['hosting'], 'managed');
            expect(result['listed'], isTrue);
            expect(result['status'], 'paused');
          }
          expect(
            (await get(endpoint, '?status=all&ownerDid=did:plc:other'))['items'],
            isEmpty,
          );
          await get(endpoint, '?status=expired', expected: 400);
          await get(endpoint, '?status=typo', expected: 400);
        }
      },
    );

    test('lists, details, tombstones, and serves the page', () async {
      final client = HttpClient();
      addTearDown(client.close);
      Future<(int, String, HttpHeaders)> get(String path) async {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}$path'),
        );
        final response = await request.close();
        return (
          response.statusCode,
          await utf8.decoder.bind(response).join(),
          response.headers,
        );
      }

      var (status, body, headers) = await get('/v1/games');
      expect(status, 200);
      expect(jsonDecode(body), {'items': []});
      expect(headers.value('access-control-allow-origin'), '*');
      await publish();
      (status, body, headers) = await get(
        '/v1/games/resolve?handle=indie.example&slug=rocket-league-of-zombies',
      );
      expect(status, 200);
      expect(jsonDecode(body)['game']['rkey'], '3kzaaaaaaaaaa');
      expect(jsonDecode(body)['slugUnique'], true);
      expect(jsonDecode(body)['cacheTags'], hasLength(4));
      final launchCheck = '/v1/games/did:plc:dev/3kzaaaaaaaaaa?launchSlug=';
      expect((await get('${launchCheck}old-title')).$1, 410);
      expect((await get('${launchCheck}rocket-league-of-zombies')).$1, 200);
      (status, body, headers) = await get(
        '/v1/games/resolve?handle=other.example&slug=rocket-league-of-zombies',
      );
      expect(status, 404);
      (status, body, headers) = await get('/v1/games?tag=action&limit=1');
      final page = jsonDecode(body) as Json;
      expect(status, 200);
      final game = (page['items'] as List).single as Json;
      expect(game['uri'], 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa');
      expect(game['record']['name'], 'Rocket League of Zombies');
      expect(game['playingNow'], 0);
      (status, body, headers) = await get('/v1/games?view=cards');
      final card = jsonDecode(body)['items'].single as Json;
      expect(card['uri'], game['uri']);
      expect(card['record']['playUrl'], game['record']['playUrl']);
      expect(card.containsKey('playingNow'), isFalse);
      expect(card.containsKey('screenshots'), isFalse);
      final check = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}/v1/games?view=cards'),
      );
      check.headers.set('if-none-match', headers.value('etag')!);
      final unchanged = await check.close();
      expect(unchanged.statusCode, 304);
      await unchanged.drain<void>();
      final counts =
          '/v1/games/playing?game=${Uri.encodeQueryComponent(card['uri'] as String)}';
      expect(jsonDecode((await get(counts)).$2)['counts'], {game['uri']: 0});
      directory.db.execute(
        'INSERT INTO feed_curation(game_uri, hidden, updated_at) VALUES (?,1,0)',
        [game['uri']],
      );
      expect(jsonDecode((await get(counts)).$2)['counts'], isEmpty);
      expect(directory.games().games, isEmpty);
      directory.db.execute('UPDATE feed_curation SET hidden=0,boost=5');
      expect(directory.games().games.single.boost, 5);
      directory.db.execute('DELETE FROM feed_curation');
      expect(directory.games().games.single.boost, 0);
      (status, body, headers) = await get(
        '/v1/games/did:plc:dev/3kzaaaaaaaaaa',
      );
      expect(status, 200);
      expect((jsonDecode(body) as Json)['game']['did'], 'did:plc:dev');
      (status, body, headers) = await get(
        '/v1/games/did:plc:dev/3kynoooooooooo',
      );
      expect(status, 404);
      await directory.onCommit(
        FirehoseCommit(
          seq: 2,
          repo: 'did:plc:dev',
          time: DateTime.utc(2026, 12, 3),
          ops: [
            const FirehoseOp(
              action: 'delete',
              path: '$catalogCollection/3kzaaaaaaaaaa',
              cid: null,
              record: null,
            ),
          ],
        ),
      );
      (status, body, headers) = await get(
        '/v1/games/did:plc:dev/3kzaaaaaaaaaa',
      );
      expect(status, 404);
      expect(
        jsonDecode(body)['error']['message'],
        'This game was unpublished.',
      );
      expect((await get('${launchCheck}rocket-league-of-zombies')).$1, 410);
      (status, body, headers) = await get('/v1/activity');
      expect((jsonDecode(body) as Json)['items'].map((i) => i['kind']), [
        'unpublish',
        'publish',
      ]);
      (status, body, headers) = await get('/hub/');
      expect(status, 200);
      expect(body, contains('Publish your game'));
      expect(body, contains('https://docs.test/games-hub/'));
      expect(
        headers.value('content-security-policy'),
        contains("script-src 'self'"),
      );
      expect(body, isNot(contains('<script>')), reason: 'no inline script');
      (status, body, headers) = await get('/hub/app.js');
      expect(status, 200);
      expect(body, contains('/v1/games'));
      (status, body, headers) = await get('/v1/games/did:plc:dev/notatid');
      expect(status, 404);
      (status, body, headers) = await get('/v1/games/one');
      expect(status, 404);
    });
  });

  group('catalog URI validation', () {
    test('catalogUriPattern matches catalog URIs and refuses others', () {
      expect(
        catalogUriPattern.hasMatch(
          'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa',
        ),
        isTrue,
      );
      expect(
        catalogUriPattern.hasMatch(
          'at://did:plc:dev/$catalogCollection/gg.devolve.neocycle',
        ),
        isTrue,
      );
      expect(
        catalogUriPattern.hasMatch(
          'at://did:plc:dev/$catalogCollection/a....',
        ),
        isFalse,
      );
      expect(
        catalogUriPattern.hasMatch(
          'at://did:plc:dev/$catalogCollection/gg.devolve',
        ),
        isFalse,
      );
      expect(
        catalogUriPattern.hasMatch('at://did:plc:dev/app.bsky.feed.post/3kz'),
        isFalse,
      );
      expect(catalogUriPattern.hasMatch('https://play.example'), isFalse);
    });

    test(
      'GameDirectory enforces verified handle ownership on reverse-domain keys',
      () async {
        final db = sqlite3.openInMemory();
        addTearDown(db.dispose);
        final directory = GameDirectory(
          db,
          source: 'http://pds.test',
          verifiedHandle: (did) async => switch (did) {
            'did:plc:owner' => 'devolve.gg',
            'did:plc:imposter' => 'evil.example',
            _ => null,
          },
        );
        final ownedRecord = listing('Neocycle Arena');
        final spoofRecord = listing('Fake Devolve');

        await directory.onCommit(
          FirehoseCommit(
            seq: 1,
            repo: 'did:plc:imposter',
            time: DateTime.utc(2026, 12, 22),
            ops: [
              FirehoseOp(
                action: 'create',
                path: '$catalogCollection/gg.devolve.neocycle',
                cid: _recordCid(spoofRecord),
                record: spoofRecord,
              ),
            ],
          ),
        );
        expect(
          directory.game('did:plc:imposter', 'gg.devolve.neocycle'),
          isNull,
        );

        await directory.onCommit(
          FirehoseCommit(
            seq: 2,
            repo: 'did:plc:owner',
            time: DateTime.utc(2026, 12, 22),
            ops: [
              FirehoseOp(
                action: 'create',
                path: '$catalogCollection/gg.devolve.neocycle',
                cid: _recordCid(ownedRecord),
                record: ownedRecord,
              ),
            ],
          ),
        );
        expect(
          directory.game('did:plc:owner', 'gg.devolve.neocycle')?.record['name'],
          'Neocycle Arena',
        );

        await directory.onCommit(
          FirehoseCommit(
            seq: 3,
            repo: 'did:plc:owner',
            time: DateTime.utc(2026, 12, 22),
            ops: const [
              FirehoseOp(
                action: 'delete',
                path: '$catalogCollection/gg.devolve.neocycle',
                cid: null,
                record: null,
              ),
            ],
          ),
        );
        expect(
          directory.game('did:plc:owner', 'gg.devolve.neocycle'),
          isNull,
        );
      },
    );
  });

  group('JetstreamConsumer & CatalogAnnouncer', () {
    test('buildAnnouncementPost computes exact UTF-8 byte offsets for facets', () {
      final post = buildAnnouncementPost(
        gameName: 'Café Break — 2026',
        tagline: 'Break every glowing brick.',
        publisherDid: 'did:plc:kxlkxipo2lid6pqmajvsxpxx',
        publisherHandle: 'hydroxide.dev',
        playUrl: 'https://example.com/play/hydroxide.dev/cafe-break-2026',
        createdAt: DateTime.utc(2026, 12, 11, 12, 0),
      );
      final text = post['text'] as String;
      final textBytes = utf8.encode(text);
      final facets = (post['facets'] as List).cast<Json>();
      expect(facets, hasLength(2));

      final mentionIdx = facets[0]['index'] as Json;
      final mentionSlice = utf8.decode(
        textBytes.sublist(
          mentionIdx['byteStart'] as int,
          mentionIdx['byteEnd'] as int,
        ),
      );
      expect(mentionSlice, '@hydroxide.dev');
      expect(
        (facets[0]['features'] as List).single,
        {
          r'$type': 'app.bsky.richtext.facet#mention',
          'did': 'did:plc:kxlkxipo2lid6pqmajvsxpxx',
        },
      );

      final linkIdx = facets[1]['index'] as Json;
      final linkSlice = utf8.decode(
        textBytes.sublist(
          linkIdx['byteStart'] as int,
          linkIdx['byteEnd'] as int,
        ),
      );
      expect(
        linkSlice,
        'https://example.com/play/hydroxide.dev/cafe-break-2026',
      );
      expect(
        (facets[1]['features'] as List).single,
        {
          r'$type': 'app.bsky.richtext.facet#link',
          'uri': 'https://example.com/play/hydroxide.dev/cafe-break-2026',
        },
      );
      expect(text.runes.length, lessThanOrEqualTo(300));
    });

    test(
      'Jetstream indexes external PDS game and CatalogAnnouncer posts once to Bluesky',
      () async {
        final db = sqlite3.openInMemory();
        addTearDown(db.dispose);

        var currentTime = DateTime.utc(2026, 12, 11, 12, 0, 0);
        var handleReads = 0;
        var confirmed = true;
        final createdPosts = <Json>[];
        final uploadedBlobs = <int>[];

        // Mock PLC directory + external publisher PDS + announcer PDS
        final mockHttp = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => mockHttp.close(force: true));
        final httpBase = 'http://127.0.0.1:${mockHttp.port}';

        const externalDid = 'did:plc:extpublisher000000000001';
        const announcerDid = 'did:plc:announcer000000000000001';
        final iconBytes = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
        final iconCid = 'bafkrei${'a' * 52}';

        mockHttp.listen((req) async {
          final path = req.uri.path;
          if (path == '/xrpc/com.atproto.identity.resolveHandle') {
            handleReads++;
            req.response.write(
              jsonEncode({'did': confirmed ? externalDid : 'did:plc:other'}),
            );
            await req.response.close();
            return;
          }
          if (path == '/plc/$externalDid') {
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'id': externalDid,
                'alsoKnownAs': ['at://indie.example'],
                'service': [
                  {
                    'id': '#atproto_pds',
                    'type': 'AtprotoPersonalDataServer',
                    'serviceEndpoint': httpBase,
                  },
                ],
              }),
            );
            await req.response.close();
            return;
          }
          if (path == '/xrpc/com.atproto.sync.getBlob') {
            req.response.headers.contentType = ContentType('image', 'png');
            req.response.add(iconBytes);
            await req.response.close();
            return;
          }
          if (path == '/announcer-pds/xrpc/com.atproto.server.createSession') {
            final body = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
            expect(body['identifier'], 'official.example');
            expect(body['password'], 'app-pass-1234');
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'did': announcerDid,
                'accessJwt': 'jwt-announcer',
              }),
            );
            await req.response.close();
            return;
          }
          if (path == '/announcer-pds/xrpc/com.atproto.repo.uploadBlob') {
            final bytes = await req.fold<List<int>>([], (a, b) => a..addAll(b));
            uploadedBlobs.add(bytes.length);
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'blob': {
                  r'$type': 'blob',
                  'ref': {r'$link': iconCid},
                  'mimeType': 'image/png',
                  'size': bytes.length,
                },
              }),
            );
            await req.response.close();
            return;
          }
          if (path == '/announcer-pds/xrpc/com.atproto.repo.createRecord') {
            final body = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
            createdPosts.add(body);
            req.response.headers.contentType = ContentType.json;
            req.response.write(
              jsonEncode({
                'uri':
                    'at://$announcerDid/app.bsky.feed.post/3lkpannc0000${createdPosts.length}',
                'cid': iconCid,
              }),
            );
            await req.response.close();
            return;
          }
          req.response.statusCode = 404;
          await req.response.close();
        });

        // Mock Jetstream WebSocket server
        final wsClients = <WebSocket>[];
        final connected = Completer<WebSocket>();
        final jsServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() async {
          for (final ws in wsClients) {
            await ws.close();
          }
          await jsServer.close(force: true);
        });
        jsServer.listen((req) async {
          final ws = await WebSocketTransformer.upgrade(req);
          wsClients.add(ws);
          if (!connected.isCompleted) connected.complete(ws);
        });

        final directory = GameDirectory(
          db,
          source: '$httpBase/local-pds',
          now: () => currentTime,
          allowPrivateNetwork: true,
        );
        final resolver = DidIdentityResolver(
          plcDirectoryUrl: '$httpBase/plc',
          entryway: Uri.parse(httpBase),
          allowPrivateNetwork: true,
          now: () => currentTime,
        );
        addTearDown(resolver.close);

        final announcer = CatalogAnnouncer(
          directory: directory,
          resolver: resolver,
          pdsUrl: Uri.parse('$httpBase/announcer-pds'),
          identifier: 'official.example',
          appPassword: 'app-pass-1234',
          siteUrl: Uri.parse('https://site.example'),
          graceWindow: const Duration(seconds: 30),
          pollInterval: const Duration(hours: 1),
          allowPrivateNetwork: true,
          now: () => currentTime,
        )..start(skipPreexisting: true);
        addTearDown(announcer.stop);

        final changed = Completer<String?>();
        final jetstream = JetstreamConsumer(
          endpoint: Uri.parse('ws://127.0.0.1:${jsServer.port}/subscribe'),
          sink: directory,
          readCursor: () => directory.cursorFor('jetstream:test'),
          writeCursor: (us) => directory.saveCursorFor('jetstream:test', us),
          resolver: resolver,
          onIdentity: (did, handle) {
            resolver.invalidate(did, handle);
            changed.complete(handle);
          },
          initialRewind: Duration.zero,
          now: () => currentTime,
        )..start();
        addTearDown(jetstream.stop);

        final ws = await connected.future.timeout(const Duration(seconds: 5));
        final rec = {
          ...listing('lime-break'),
          'name': 'Lime Break',
          'tagline': 'Break every brick.',
          'icon': {
            r'$type': 'blob',
            'ref': {r'$link': iconCid},
            'mimeType': 'image/png',
            'size': iconBytes.length,
          },
        };
        final recCid = _recordCid(rec);

        // 1. Send create commit over Jetstream
        ws.add(
          jsonEncode({
            'did': externalDid,
            'time_us': currentTime.microsecondsSinceEpoch,
            'kind': 'commit',
            'commit': {
              'operation': 'create',
              'collection': catalogCollection,
              'rkey': 'alacyitcnjyn6',
              'record': rec,
              'cid': recCid,
            },
          }),
        );

        // Wait for Jetstream commit to index
        for (var i = 0; i < 50 && directory.games().games.isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(directory.games().games, hasLength(1));
        final indexed = directory.games().games.single;
        expect(indexed.source, httpBase);
        expect(await resolver.resolveHandle('indie.example'), externalDid);
        expect(handleReads, 1);
        expect(await resolver.resolveHandle('unconfirmed.example'), isNull);
        expect(directory.cursorFor('jetstream:test'), currentTime.microsecondsSinceEpoch);

        ws.add(
          jsonEncode({
            'did': externalDid,
            'kind': 'identity',
            'time_us': currentTime.microsecondsSinceEpoch + 1,
            'identity': {'handle': 'indie.example'},
          }),
        );
        expect(
          await changed.future.timeout(const Duration(seconds: 3)),
          'indie.example',
        );
        expect(await resolver.resolveHandle('indie.example'), externalDid);
        expect(handleReads, 3);

        // Before grace window elapses: nothing posted yet
        await announcer.drainNow();
        expect(createdPosts, isEmpty);

        // Advance past grace window: posts once with mention + friendly URL + thumb
        currentTime = currentTime.add(const Duration(seconds: 31));
        await announcer.drainNow();
        expect(createdPosts, hasLength(1));
        expect(uploadedBlobs, [iconBytes.length]);

        final postRecord = createdPosts.single['record'] as Json;
        expect(
          postRecord['text'],
          contains('New game: Lime Break by @indie.example'),
        );
        expect(
          postRecord['text'],
          contains('https://site.example/play/indie.example/lime-break'),
        );
        expect(
          ((postRecord['embed'] as Json)['external'] as Json)['thumb'],
          isNotNull,
        );

        // 2. Subsequent build update on the same rkey does NOT re-announce
        final updatedRec = {
          ...rec,
          'tagline': 'Break every brick — v2.',
        };
        ws.add(
          jsonEncode({
            'did': externalDid,
            'time_us': currentTime.microsecondsSinceEpoch + 100,
            'kind': 'commit',
            'commit': {
              'operation': 'update',
              'collection': catalogCollection,
              'rkey': 'alacyitcnjyn6',
              'record': updatedRec,
              'cid': _recordCid(updatedRec),
            },
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 100));
        currentTime = currentTime.add(const Duration(seconds: 60));
        await announcer.drainNow();
        expect(createdPosts, hasLength(1));

        // 3. A game unpublished within the grace window is NOT announced
        final ephemeralRec = {
          ...listing('oops-test'),
          'name': 'Oops Test',
        };
        final ephemeralCid = _recordCid(ephemeralRec);
        ws.add(
          jsonEncode({
            'did': externalDid,
            'time_us': currentTime.microsecondsSinceEpoch + 200,
            'kind': 'commit',
            'commit': {
              'operation': 'create',
              'collection': catalogCollection,
              'rkey': '3lkpephemeral',
              'record': ephemeralRec,
              'cid': ephemeralCid,
            },
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        ws.add(
          jsonEncode({
            'did': externalDid,
            'time_us': currentTime.microsecondsSinceEpoch + 300,
            'kind': 'commit',
            'commit': {
              'operation': 'delete',
              'collection': catalogCollection,
              'rkey': '3lkpephemeral',
            },
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 60));
        currentTime = currentTime.add(const Duration(seconds: 60));
        await announcer.drainNow();
        expect(createdPosts, hasLength(1));

        // A claimed alias can stop resolving between indexing and posting.
        confirmed = false;
        resolver.invalidate(externalDid, 'indie.example');
        ws.add(
          jsonEncode({
            'did': externalDid,
            'time_us': currentTime.microsecondsSinceEpoch,
            'kind': 'commit',
            'commit': {
              'operation': 'create',
              'collection': catalogCollection,
              'rkey': 'alacyitcnjyn7',
              'record': ephemeralRec,
              'cid': ephemeralCid,
            },
          }),
        );
        for (var i = 0; i < 50 && directory.games().games.length < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(directory.games().games, hasLength(2));
        currentTime = currentTime.add(const Duration(seconds: 61));
        await announcer.drainNow();
        expect(createdPosts, hasLength(2));
        final fallback = createdPosts.last['record'] as Json;
        expect(fallback['text'], isNot(contains('indie.example')));
        expect(
          fallback['text'],
          contains('/play/${Uri.encodeComponent(externalDid)}/oops-test'),
        );
        expect(
          jsonEncode(fallback['facets']),
          isNot(contains('facet#mention')),
        );
      },
    );
  });
}
