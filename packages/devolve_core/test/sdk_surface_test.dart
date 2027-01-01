import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_atproto/devolve_atproto.dart' as at;
import 'package:devolve_core/devolve_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _publisherDid = 'did:plc:cccccccccccccccccccccccc';
const _aliceDid = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _bobDid = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
const _guestDid = 'did:plc:dddddddddddddddddddddddd';
const _gameUri = 'at://$_publisherDid/gg.devolve.game.catalog/3k2a222222223';
final _appView = Uri.https('api.example.com');
final _realtime = Uri.https('play.example.com');
final _playUrl = Uri.https('play.example.com', '/g/chess');
final _alicePds = Uri.https('alice.pds.example');
final _guestPds = Uri.https('guest.pds.example');

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status);

/// In-memory multi-repo PDS + PLC directory mock for testing Worlds, World State,
/// Player Content, and Guest Account Migration end-to-end.
class _FakeAtprotoNetwork {
  final Map<String, Map<String, Map<String, ({String cid, Map<String, dynamic> value})>>>
  repos = {};
  final Map<String, Uint8List> blobs = {};
  int _seq = 0;
  bool failNextSwap = false;

  String _nextCid() => 'cid-${++_seq}';

  Map<String, ({String cid, Map<String, dynamic> value})> _collection(
    String did,
    String collection,
  ) => repos
      .putIfAbsent(did, () => {})
      .putIfAbsent(collection, () => {});

  http.Client pdsClientFor(String expectedDid) => MockClient((request) async {
    final path = request.url.path;
    if (path == '/xrpc/com.atproto.repo.getRecord') {
      final repo = request.url.queryParameters['repo']!;
      final col = request.url.queryParameters['collection']!;
      final rkey = request.url.queryParameters['rkey']!;
      final entry = _collection(repo, col)[rkey];
      if (entry == null) return _json({'error': 'RecordNotFound'}, 400);
      return _json({
        'uri': 'at://$repo/$col/$rkey',
        'cid': entry.cid,
        'value': entry.value,
      });
    }
    if (path == '/xrpc/com.atproto.repo.listRecords') {
      final repo = request.url.queryParameters['repo']!;
      final col = request.url.queryParameters['collection']!;
      final entries = _collection(repo, col).entries
          .map(
            (e) => {
              'uri': 'at://$repo/$col/${e.key}',
              'cid': e.value.cid,
              'value': e.value.value,
            },
          )
          .toList();
      return _json({'records': entries});
    }
    if (path == '/xrpc/com.atproto.repo.putRecord') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final repo = body['repo'] as String;
      expect(repo, expectedDid);
      final col = body['collection'] as String;
      final rkey = body['rkey'] as String;
      final record = body['record'] as Map<String, dynamic>;
      final map = _collection(repo, col);
      final existing = map[rkey];
      if (failNextSwap) {
        failNextSwap = false;
        return _json({'error': 'InvalidSwap'}, 400);
      }
      if (body.containsKey('swapRecord')) {
        final expected = body['swapRecord'];
        if (expected == null && existing != null) {
          return _json({'error': 'InvalidSwap'}, 400);
        }
        if (expected != null && existing?.cid != expected) {
          return _json({'error': 'InvalidSwap'}, 400);
        }
      }
      final cid = _nextCid();
      map[rkey] = (cid: cid, value: record);
      return _json({'uri': 'at://$repo/$col/$rkey', 'cid': cid});
    }
    if (path == '/xrpc/com.atproto.repo.deleteRecord') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      final repo = body['repo'] as String;
      expect(repo, expectedDid);
      final col = body['collection'] as String;
      final rkey = body['rkey'] as String;
      _collection(repo, col).remove(rkey);
      return http.Response('', 204);
    }
    if (path == '/xrpc/com.atproto.repo.uploadBlob') {
      final bytes = Uint8List.fromList(request.bodyBytes);
      final cid = at.fileCid(bytes);
      final mime =
          request.headers['content-type'] ?? 'application/octet-stream';
      blobs[cid] = bytes;
      return _json({
        'blob': {
          r'$type': 'blob',
          'ref': {r'$link': cid},
          'mimeType': mime,
          'size': bytes.length,
        },
      });
    }
    if (path == '/xrpc/com.atproto.sync.getBlob') {
      final cid = request.url.queryParameters['cid']!;
      final bytes = blobs[cid];
      if (bytes == null) return _json({'error': 'BlobNotFound'}, 404);
      return http.Response.bytes(bytes, 200);
    }
    fail('Unexpected PDS request: ${request.method} ${request.url}');
  });

  http.Client publicClient({List<Map<String, dynamic>>? directoryItems}) =>
      MockClient((request) async {
        final uri = request.url;
        if (uri.host == 'plc.directory') {
          final did = uri.path.substring(1);
          final pds = did == _guestDid
              ? _guestPds.toString()
              : _alicePds.toString();
          return _json({
            'id': did,
            'service': [
              {
                'id': '#atproto_pds',
                'type': 'AtprotoPersonalDataServer',
                'serviceEndpoint': pds,
              },
            ],
          });
        }
        if (uri.path == '/xrpc/com.atproto.repo.getRecord') {
          final repo = uri.queryParameters['repo']!;
          final col = uri.queryParameters['collection']!;
          final rkey = uri.queryParameters['rkey']!;
          final entry = _collection(repo, col)[rkey];
          if (entry == null) return _json({'error': 'RecordNotFound'}, 400);
          return _json({
            'uri': 'at://$repo/$col/$rkey',
            'cid': entry.cid,
            'value': entry.value,
          });
        }
        if (uri.path == '/xrpc/com.atproto.sync.getBlob') {
          final cid = uri.queryParameters['cid']!;
          final bytes = blobs[cid];
          if (bytes == null) return _json({'error': 'BlobNotFound'}, 404);
          return http.Response.bytes(bytes, 200);
        }
        if (uri.host == _appView.host && uri.path == '/v1/worlds') {
          return _json({'items': directoryItems ?? const []});
        }
        fail('Unexpected public request: ${request.method} $uri');
      });
}

class _FakeAgentSocket implements GameConnection {
  final _incoming = StreamController<Uint8List>.broadcast();
  final List<Map<String, dynamic>> sent = [];
  bool _open = true;
  int? _closeCode;
  String? _closeReason;

  @override
  bool get open => _open;

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  @override
  Stream<Uint8List> get messages => _incoming.stream;

  @override
  void send(Uint8List bytes) {
    if (!_open) return;
    sent.add(jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>);
  }

  void push(Map<String, dynamic> frame) {
    if (_open) _incoming.add(Uint8List.fromList(utf8.encode(jsonEncode(frame))));
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!_open) return;
    _open = false;
    _closeCode = code;
    _closeReason = reason;
    await _incoming.close();
  }
}

void main() {
  test('Devolve(game: ...) exposes publisherDid, world lifecycle, getWorld, and hasWorldLink', () async {
    final net = _FakeAtprotoNetwork();
    final devolve = Devolve(
      game: _gameUri,
      appView: _appView,
      realtimeOrigin: _realtime,
      playUrl: _playUrl,
      publicClient: net.publicClient(),
      onSignIn: ({required String handle}) async => PlayerSession.authorized(
        did: _aliceDid,
        handle: handle,
        pdsUrl: _alicePds,
        client: net.pdsClientFor(_aliceDid),
      ),
    );

    expect(devolve.gameUri, _gameUri);
    expect(devolve.publisherDid, _publisherDid);
    expect(devolve.gameScope, 'g/$_publisherDid/3k2a222222223');
    expect(await devolve.currentUser(), isNull);

    final alice = await devolve.signIn(handle: 'alice.example.com');
    expect(alice.did, _aliceDid);
    expect(alice.handle, 'alice.example.com');
    expect(alice.isGuest, isFalse);
    expect(await devolve.currentUser(), alice);

    final world = await alice.createWorld(
      label: 'Friday Chess',
      capacity: 4,
      listed: true,
      requireInvite: true,
      lifetime: const Duration(hours: 24),
    );
    expect(world.ownerDid, _aliceDid);
    expect(world.label, 'Friday Chess');
    expect(world.status, WorldStatus.active);
    expect(world.expiresAt, isNotNull);

    final playLink = world.createPlayLink();
    expect(devolve.hasWorldLink(playLink), isTrue);
    expect(devolve.hasWorldLink(_playUrl), isFalse);
    expect(
      devolve.hasWorldLink(playLink.replace(host: 'evil.example.com')),
      isFalse,
    );

    // Pause, inspect via getWorld, resume without expiry, rotate invite, then delete.
    final paused = await alice.pauseWorld(world);
    expect(paused.status, WorldStatus.paused);
    final loadedPaused = await devolve.getWorld(world.uri);
    expect(loadedPaused, isNotNull);
    expect(loadedPaused!.status, WorldStatus.paused);

    final resumed = await alice.resumeWorld(paused, clearExpiry: true);
    expect(resumed.status, WorldStatus.active);
    expect(resumed.expiresAt, isNull);

    final rotated = await alice.updateWorld(
      resumed,
      label: 'Saturday Blitz',
      rotateInvite: true,
      allowedDids: [_bobDid],
    );
    expect(rotated.label, 'Saturday Blitz');
    expect(rotated.record.allowedDids, unorderedEquals([_aliceDid, _bobDid]));
    expect(rotated.createPlayLink().fragment, isNot(playLink.fragment));

    await alice.deleteWorld(rotated);
    expect(await devolve.getWorld(world.uri), isNull);
  });

  test('World config round-trips on gg.devolve.world and world.recordKey keys custom player records', () async {
    final net = _FakeAtprotoNetwork();
    final devolve = Devolve(
      game: _gameUri,
      appView: _appView,
      realtimeOrigin: _realtime,
      playUrl: _playUrl,
      publicClient: net.publicClient(),
    );
    final alice = devolve.attachSession(
      PlayerSession.authorized(
        did: _aliceDid,
        pdsUrl: _alicePds,
        client: net.pdsClientFor(_aliceDid),
      ),
    );
    final world = await alice.createWorld(
      capacity: 4,
      listed: false,
      config: {'map': 'courtyard', 'round': 1},
    );
    expect(world.uri, startsWith('at://$_aliceDid/gg.devolve.world/'));
    expect(world.recordKey, hasLength(64));
    expect(world.config, {'map': 'courtyard', 'round': 1});

    final loaded = await devolve.getWorld(world.uri);
    expect(loaded?.config, {'map': 'courtyard', 'round': 1});

    // Owner updates slow-changing config directly on gg.devolve.world.
    final rotated = await alice.updateWorld(
      world,
      config: {'map': 'station', 'round': 2},
    );
    expect(rotated.config, {'map': 'station', 'round': 2});
    expect((await devolve.getWorld(world.uri))?.config, {
      'map': 'station',
      'round': 2,
    });

    // Multi-player turns use real game collections keyed by world.recordKey.
    await alice.setRecord('com.example.chess.moves', world.recordKey, {
      'world': world.uri,
      'moves': ['e2e4'],
    });
    net.failNextSwap = true;
    final updatedMoves = await alice.updateRecord(
      'com.example.chess.moves',
      world.recordKey,
      (current) => {
        'world': world.uri,
        'moves': [...((current?['moves'] as List?) ?? const []), 'c7c5'],
      },
    );
    expect(updatedMoves.value['moves'], ['e2e4', 'c7c5']);

    final watched = await devolve
        .publicRepo(alice.did)
        .collection('com.example.chess.moves')
        .watch(
          world.recordKey,
          interval: const Duration(milliseconds: 50),
        )
        .first;
    expect(watched?.value['moves'], ['e2e4', 'c7c5']);
  });

  test('Player Content helpers and guest linkAccount migrate records and blobs', () async {
    final net = _FakeAtprotoNetwork();
    final guestClient = net.pdsClientFor(_guestDid);
    final aliceClient = net.pdsClientFor(_aliceDid);
    final accountStore = defaultGuestAccountStore(_appView);
    await accountStore.save(GuestDeviceAccount(
      did: _guestDid,
      handle: 'guest.devolve.gg',
      recoveryKey: Es256KeyPair.generate().privateJwk,
    ));
    var linked = false;
    var failLink = true;
    final devolve = Devolve(
      game: _gameUri,
      appView: _appView,
      realtimeOrigin: _realtime,
      playUrl: _playUrl,
      publicClient: net.publicClient(),
      accountStore: accountStore,
      httpClient: MockClient((request) async {
        if (request.url.path == '/ident/nonce') {
          expect(request.url.queryParameters['did'], _guestDid);
          return _json({'nonce': 'link-nonce'});
        }
        expect(request.url.path, '/ident/link');
        expect(request.headers['Authorization'], 'Bearer gs_alice');
        final body = jsonDecode(request.body) as Map;
        expect(body['guestDid'], _guestDid);
        expect(body['permanentDid'], _aliceDid);
        expect(body['nonce'], 'link-nonce');
        expect(body['assertion'], isNotEmpty);
        if (failLink) return _json({'error': {'code': 'link_failed'}}, 503);
        linked = true;
        return _json({'status': 'ok', 'guestDid': _guestDid, 'blueskyDid': _aliceDid});
      }),
      onLinkAccount: ({required String handle, required GuestPlayerSession guest}) async =>
          PlayerSession.authorized(
            did: _aliceDid,
            handle: handle,
            pdsUrl: _alicePds,
            client: aliceClient,
            appViewSession: 'gs_alice',
          ),
    );

    final guestSession = GuestPlayerSession(
      did: _guestDid,
      handle: 'guest.devolve.gg',
      session: 'gs_123',
      sessionExpiresAt: DateTime.utc(2030),
      pdsUrl: _guestPds,
      pdsAccessJwt: 'guest-jwt',
      pdsClient: guestClient,
    );
    final guestUser = devolve.attachSession(guestSession);
    expect(guestUser.isGuest, isTrue);

    final glbBytes = Uint8List.fromList([0x67, 0x6c, 0x54, 0x46, 2, 0, 0, 0]);
    final blob = await guestUser.uploadBlob(
      glbBytes,
      mimeType: 'model/gltf-binary',
    );
    await guestUser.setRecord('com.example.chess.pieceSet', 'marble', {
      'name': 'Carrara Marble',
      'knightModel': blob.toJson(),
    });
    await guestUser.updateRecord('com.example.chess.progress', 'main', (curr) => {
      'completedPuzzles': ((curr?['completedPuzzles'] as int?) ?? 0) + 1,
    });
    expect(
      (await guestUser.getRecord('com.example.chess.progress', 'main'))
          ?.value['completedPuzzles'],
      1,
    );
    await guestUser.deleteRecord('com.example.chess.progress', 'main');
    expect(
      await guestUser.getRecord('com.example.chess.progress', 'main'),
      isNull,
    );

    // Link guest account and migrate com.example.chess.pieceSet to Alice's repo.
    await expectLater(guestUser.linkAccount(
      handle: 'alice.example.com',
      migrateCollections: ['com.example.chess.pieceSet'],
    ), throwsA(isA<GuestIdentityException>()));
    expect(await guestUser.getRecord('com.example.chess.pieceSet', 'marble'), isNotNull);
    expect(await devolve.currentUser(), guestUser);
    failLink = false;
    final permanent = await guestUser.linkAccount(
      handle: 'alice.example.com',
      migrateCollections: ['com.example.chess.pieceSet'],
      httpClient: guestClient,
    );
    expect(permanent.did, _aliceDid);
    expect(permanent.isGuest, isFalse);
    expect(linked, isTrue);
    expect(await devolve.currentUser(), permanent);

    // Guest copy deleted after migration; permanent repo has verified record + blob.
    expect(
      await devolve
          .publicRepo(_guestDid)
          .collection('com.example.chess.pieceSet')
          .load('marble'),
      isNull,
    );
    final migrated = await devolve
        .publicRepo(_aliceDid)
        .collection('com.example.chess.pieceSet')
        .load('marble');
    expect(migrated, isNotNull);
    expect(migrated!.value['name'], 'Carrara Marble');
    final verifiedBytes = await devolve
        .publicRepo(_aliceDid)
        .readBlob(parseBlob(migrated.value['knightModel']), maxBytes: 1024);
    expect(verifiedBytes, glbBytes);
  });

  test('Design Mode registers custom tools + capture_viewport, handles MCP calls, and revokes on exit', () async {
    final socket = _FakeAgentSocket();
    var entered = 0;
    var exited = 0;
    var rendered = 0;
    final fakePng = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3]);

    final devolve = Devolve(
      game: _gameUri,
      appView: _appView,
      realtimeOrigin: _realtime,
      playUrl: _playUrl,
      agentSocketConnector: (uri, {protocols}) async => socket,
    );

    devolve.registerDesignMode(
      label: 'Craft Chess Pieces',
      instructions: 'Call set_piece_mesh then capture_viewport.',
      render: () => rendered++,
      captureViewport: () => fakePng,
      onEnter: () => entered++,
      onExit: () => exited++,
      tools: [
        DesignTool(
          name: 'set_piece_mesh',
          description: 'Replace one piece mesh.',
          handler: (args) => {'ok': true, 'piece': args['piece']},
        ),
      ],
    );

    expect(devolve.inDesignMode, isFalse);
    final pairing = await devolve.enterDesignMode();
    expect(devolve.inDesignMode, isTrue);
    expect(devolve.activeDesignPairing, pairing);
    expect(entered, 1);
    expect(pairing.endpoint.toString(), startsWith('https://play.example.com/agent/mcp/'));

    // Wait for the initial register message to flush over the backhaul socket.
    await Future<void>.delayed(Duration.zero);
    expect(socket.sent, hasLength(1));
    expect(socket.sent.first['type'], 'register');
    final registeredTools = (socket.sent.first['tools'] as List)
        .cast<Map<String, dynamic>>()
        .map((t) => t['name'])
        .toList();
    expect(registeredTools, ['set_piece_mesh', 'capture_viewport']);

    // Invoke custom tool.
    socket.push({
      'type': 'call',
      'id': 'call-1',
      'tool': 'set_piece_mesh',
      'args': {'piece': 'knight'},
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(socket.sent.last['id'], 'call-1');
    expect(socket.sent.last['ok'], isTrue);
    final textItem =
        (socket.sent.last['content'] as List).single as Map<String, dynamic>;
    expect(jsonDecode(textItem['text'] as String), {
      'ok': true,
      'piece': 'knight',
    });

    // Invoke automatic capture_viewport tool (renders before capturing PNG).
    socket.push({
      'type': 'call',
      'id': 'call-2',
      'tool': 'capture_viewport',
      'args': <String, dynamic>{},
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(rendered, 1);
    expect(socket.sent.last['id'], 'call-2');
    expect(socket.sent.last['ok'], isTrue);
    final imgItem =
        (socket.sent.last['content'] as List).single as Map<String, dynamic>;
    expect(imgItem['type'], 'image');
    expect(imgItem['mimeType'], 'image/png');
    expect(base64Decode(imgItem['data'] as String), fakePng);

    // Exit revokes pairing and closes socket.
    await devolve.exitDesignMode();
    expect(devolve.inDesignMode, isFalse);
    expect(devolve.activeDesignPairing, isNull);
    expect(exited, 1);
    expect(socket.open, isFalse);
  });
}
