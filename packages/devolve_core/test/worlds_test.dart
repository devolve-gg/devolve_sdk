import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _host = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _friend = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
const _publisher = 'did:plc:cccccccccccccccccccccccc';
const _game = 'at://$_publisher/gg.devolve.game.catalog/3k2a222222222';
const _blob = 'bafkreiecrd5gcsai5ryeccqiicxp55qjhd6om6qnyaftzksz42372wafu4';
final _play = Uri.https('play.example.com', '/games/example');
final _gateway = Uri.https('cdn.example.com');
final _app = Uri.https('app.example.com');

http.Response _ok(Object value) => http.Response(jsonEncode(value), 200);

void main() {
  late Map<String, Map<String, dynamic>> records;
  late PlayerSession player;
  late http.Client reads;
  late List<Uri> requests;
  late List<Object?> items;
  late Map<String, dynamic> release;
  late Uri server;
  late PlayTicketSigner signer;
  late int mints;

  GameWorlds worlds({
    WorldHosting hosting = WorldHosting.publisher,
    String did = _host,
  }) => Devolve.node(_app.toString(), allowedRealtimeOrigins: [server.toString()])
      .worlds
      .forGame(
        gameUri: _game,
        playUrl: _play,
        hosting: hosting,
        realtimeOrigin: server,
        gateway: _gateway,
        publicClient: reads,
        ticketProvider: (id) async {
          mints++;
          return signer.issue(did: did, hostDid: id.hostDid, tid: id.rkey);
        },
      );

  test('a game cannot bypass the facade origin policy', () {
    final sdk = Devolve.node(_app.toString());
    expect(
      () => sdk.worlds.forGame(
        gameUri: _game,
        playUrl: _play,
        hosting: WorldHosting.publisher,
        realtimeOrigin: Uri.https('other.example.com'),
      ),
      throwsArgumentError,
    );
  });

  setUp(() {
    server = Uri.https('worlds.example.com');
    records = {};
    requests = [];
    items = [];
    release = {};
    mints = 0;
    signer = PlayTicketSigner('local-world-test-key');
    player = PlayerSession.authorized(
      did: _host,
      pdsUrl: Uri.https('host.example.com'),
      client: MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/xrpc/com.atproto.repo.putRecord');
        final body = jsonDecode(request.body) as Map;
        expect(body['repo'], _host);
        expect(body['collection'], worldCollection);
        expect(body.containsKey('swapRecord'), isTrue);
        expect(body['swapRecord'], isNull);
        final key = body['rkey'] as String;
        expect(key, matches(r'^[234567a-z]{13}$'));
        expect(records.containsKey(key), isFalse);
        records[key] = body['record'];
        return _ok({'uri': WorldId(_host, key).atUri, 'cid': 'first'});
      }),
    );
    reads = MockClient((request) async {
      final uri = request.url;
      requests.add(uri);
      expect(request.method, 'GET');
      expect(request.headers.containsKey('authorization'), isFalse);
      if (uri == Uri.https('plc.directory', '/$_host')) {
        return _ok({
          'id': _host,
          'service': [
            {
              'id': '#atproto_pds',
              'type': 'AtprotoPersonalDataServer',
              'serviceEndpoint': 'https://host.example.com',
            },
          ],
        });
      }
      if (uri.host == 'host.example.com') {
        expect(uri.path, '/xrpc/com.atproto.repo.getRecord');
        expect(uri.queryParameters['repo'], _host);
        expect(uri.queryParameters['collection'], worldCollection);
        final key = uri.queryParameters['rkey']!;
        if (!records.containsKey(key)) {
          return http.Response('{"error":"RecordNotFound"}', 400);
        }
        return _ok({
          'uri': WorldId(_host, key).atUri,
          'cid': 'current',
          'value': records[key],
        });
      }
      if (uri.host == _app.host && uri.path == '/v1/worlds') {
        return _ok({'items': items});
      }
      if (uri ==
          _gateway.resolve(
            '/g/cccccccccccccccccccccccc/3k2a222222222/release.json',
          )) {
        return _ok(release);
      }
      fail('Unexpected request $uri');
    });
  });

  test('a game creates a destination independently of a connection', () async {
    final game = worlds().forUser(player);
    expect(game.user.did, _host);
    expect(game.user.isGuest, isFalse);
    final world = await game.createWorld(
      capacity: 3,
      listed: false,
      requireInvite: true,
      allowedDids: [_friend],
    );
    expect(world.ownerDid, game.user.did);
    expect(world.gameUri, game.uri);
    expect(world.capacity, 3);
    expect(world.record.allowedDids, unorderedEquals([_host, _friend]));
    final link = world.createPlayLink();
    final resolved = await game.worlds.resolve(link);
    expect(resolved.createPlayLink(), link);
    expect(resolved.ownerDid, _host);
    expect(resolved.status, world.status);
    expect(resolved.expiresAt, world.expiresAt);
    expect(mints, 0);

    records.clear();
    await expectLater(game.user.connectRelay(resolved), throwsStateError);
    expect(mints, 0);
  });

  test(
    'invite-only host and friend exchange data, a forwarded link fails the DID check',
    () async {
      final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server = Uri.parse('http://127.0.0.1:${listener.port}');
      var wakes = 0;
      final realtime = RealtimeServer(
        playTicketSigner: signer,
        fetchWorldRecord: (host, key) async =>
            host == _host ? records[key] : null,
        worldBuilder: (key, config) {
          wakes++;
          expect(config['game'], _game);
          expect(config['capacity'], 2);
          return (
            instance: WorldInstance(_Echo(), worldKey: key),
            destroyOnIdle: true,
            onDispose: null,
          );
        },
      );
      listener.listen(realtime.handle);
      addTearDown(() async {
        await listener.close(force: true);
        await realtime.close();
      });
      final world = await worlds().create(
        player: player,
        listed: false,
        requireInvite: true,
        capacity: 2,
        allowedDids: [_friend],
      );
      final link = world.createInvite();
      expect(link.queryParameters, {'world': world.id.key});
      expect(link.fragment, matches(r'^invite=[a-zA-Z0-9_-]{43}$'));
      final secret = link.fragment.substring(7);
      expect(world.record.allowedDids, unorderedEquals([_friend, _host]));
      expect(jsonEncode(records), isNot(contains(secret)));
      expect(world.record.inviteHash, hasLength(64));
      expect(world.record.endpoint, endsWith('/play/${world.id.key}'));
      expect(requests, isEmpty);
      expect(wakes, 0);
      final outsider = worlds(did: _publisher);
      final denied = throwsA(
        isA<StateError>().having(
          (error) => error.toString(),
          'error message',
          allOf(
            contains('Could not connect'),
            isNot(contains(secret)),
            isNot(contains('pt_')),
          ),
        ),
      );
      await expectLater(outsider.join(link), denied);
      expect(wakes, 0);
      final host = await world.join();
      addTearDown(host.close);
      final peer = await worlds(did: _friend).join(link);
      addTearDown(peer.close);
      final echo = host.messages.first;
      peer.sendBytes(Uint8List.fromList([1, 2, 3]));
      expect(await echo.timeout(const Duration(seconds: 3)), [1, 2, 3]);
      expect(wakes, 1);
      await expectLater(outsider.join(link), denied);
      expect(wakes, 1);
      final retry = await peer.ticketRefresher!();
      expect(
        retry.queryParameters['ticket'],
        isNot(peer.uri.queryParameters['ticket']),
      );
      expect(retry.queryParameters['invite'], secret);
      expect(requests.join(), isNot(contains(secret)));
      expect(mints, 5);
    },
  );

  test(
    'untrusted links and wrong secrets fail before minting a ticket',
    () async {
      final client = worlds();
      final world = await client.create(
        player: player,
        listed: false,
        requireInvite: true,
        capacity: 3,
      );
      final link = world.createInvite();
      for (final bad in [
        link.replace(host: 'fake.example.com'),
        link.replace(path: '/another'),
        link.replace(query: 'world=invalid'),
        link.replace(query: 'world=bad/3k2a222222222'),
        link.replace(query: '${link.query}&${link.query}'),
        link.replace(query: '${link.query}&ticket=abc'),
        link.replace(fragment: 'invite=short'),
      ]) {
        await expectLater(client.join(bad), throwsFormatException);
      }
      expect(requests, isEmpty);
      await expectLater(
        client.join(link.removeFragment()),
        throwsFormatException,
      );
      await expectLater(
        client.join(link.replace(fragment: 'invite=${'x' * 43}')),
        throwsFormatException,
      );
      expect(mints, 0);
    },
  );

  test(
    'directory filters by game, hosting, listed and status, joining rechecks the PDS',
    () async {
      final client = worlds();
      final world = await client.create(
        player: player,
        listed: true,
        capacity: 4,
        label: 'Example',
      );
      final row = {
        'did': _host,
        'rkey': world.id.rkey,
        'uri': world.id.atUri,
        ...world.record.toJson(),
      };
      items.addAll([
        null,
        {'bad': true},
        {...row, 'status': 'paused'},
        {...row, 'listed': false},
        {...row, 'expiresAt': '2020-01-01T00:00:00Z'},
        {...row, 'game': _game.replaceFirst(_publisher, _friend)},
        {...row, 'hosting': 'managed'},
        {...row, 'hosting': 'other'},
        {...row, 'endpoint': 'wss://attacker.example.com/play/${world.id.key}'},
        row,
      ]);
      final entry = (await client.discover(ownerDid: _host, limit: 10)).single;
      expect(requests.single.queryParameters, {
        'game': _game,
        'status': 'active',
        'ownerDid': _host,
        'limit': '10',
      });
      expect(entry.id.atUri, world.id.atUri);
      expect(entry.record.label, 'Example');
      expect(entry.createInvite().hasFragment, isFalse);
      for (final change in [
        {'status': 'paused'},
        {'hosting': 'managed'},
        {'game': _game.replaceFirst(_publisher, _friend)},
        {
          'createdAt': '2020-01-01T00:00:00Z',
          'expiresAt': '2020-01-02T00:00:00Z',
        },
        {'endpoint': 'wss://other.example.com/play/${world.id.key}'},
        {'endpoint': 'wss://worlds.example.com/play/other'},
      ]) {
        records[entry.id.rkey] = {...world.record.toJson(), ...change};
        await expectLater(entry.join(), throwsStateError);
      }
      records.clear();
      await expectLater(entry.join(), throwsStateError);
      expect(mints, 0);
    },
  );

  test(
    'player-hosted worlds publish a server address without loading a worker',
    () async {
      final client = worlds(hosting: WorldHosting.player);
      final world = await client.create(
        player: player,
        listed: false,
        capacity: 5,
        init: {'map': 1},
      );
      expect(world.record.config, {
        'init': {'map': 1},
      });
      expect(world.record.hosting, WorldHosting.player);
      expect(world.createInvite().hasFragment, isFalse);
      expect(requests, isEmpty);
      await expectLater(
        client.create(
          player: player,
          listed: false,
          requireInvite: true,
          capacity: 3,
          allowedDids: [],
        ),
        throwsArgumentError,
      );
      expect(records, hasLength(1));
    },
  );

  test(
    'managed worlds support stock relay without a worker and validate room-worker capacity and module CID',
    () async {
      final client = worlds(hosting: WorldHosting.managed);
      Future<World> publish(int capacity) => client.create(
        player: player,
        listed: true,
        capacity: capacity,
      );
      // A release with no room-worker service uses the built-in stock relay.
      final stockWorld = await publish(2);
      expect(stockWorld.record.config, isNull);
      expect(records, hasLength(1));
      records.clear();

      release = {
        'services': ['stateless-worker', 'stateful-worker'],
        'worker': {
          'module': 'worker.wasm',
          'world': {
            'capacity': 4,
            'tickHz': 30,
            'callers': ['guest'],
          },
        },
        'files': [],
      };
      await expectLater(publish(5), throwsRangeError);
      await expectLater(publish(2), throwsFormatException);
      expect(records, isEmpty);
      release['files'] = [
        {
          'path': 'worker.wasm',
          'blob': {
            'ref': {r'$link': _blob},
          },
        },
      ];
      final world = await publish(3);
      expect(world.record.config, {'blob': _blob, 'tickHz': 30});
      expect(records, hasLength(1));
      expect(
        requests.every((url) => url.path.endsWith('/release.json')),
        isTrue,
      );
    },
  );
}

class _Echo implements WorldModule {
  @override
  int get capacity => 2;
  @override
  int get tick => 0;
  @override
  double get elapsed => 0;
  late WorldSink sink;
  @override
  void attachSink(WorldSink sink) => this.sink = sink;
  @override
  void onInput(int slot, Uint8List bytes) => sink.send(bytes);
  @override
  void onJoin(int slot, String peerId) {}
  @override
  void onDisconnect(int slot) {}
  @override
  void onReconnect(int slot) {}
  @override
  void onLeave(int slot) {}
  @override
  void update(double seconds) {}
  @override
  void dispose() {}
}
