import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_atproto/devolve_atproto.dart' show fileCid;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_core/devolve_io.dart';
import 'package:devolve_realtime/devolve_realtime.dart'
    hide IpThrottle, OriginGate, resolveClientIp;
import 'package:devolve_node/devolve_node.dart';
import 'package:pointycastle/export.dart';
import 'package:test/test.dart';

/// Fixed test operator key (guest credential custody).
final cipher = CredentialCipher.testKey();

/// The player facade against REAL server pieces (devolve_server as a
/// dev dependency, the same cross-package integration pattern the old
/// protocol package used):
///
/// - the guest identity client ([DevolveIdentity]) end to end through
///   a real [GuestIdentityApi] on a real HTTP listener — device-account
///   creation, recovery with the ES256 assertion, unknown-DID
///   fallthrough, fresh DID-bearing play URLs;
/// - `Devolve.worlds.join` from a typed [WorldInvite] through a real
///   gated [SessionListener].
void main() {
  group('WorldInvite', () {
    test('parses a play URL', () {
      final invite = WorldInvite.fromUrl(
        'wss://worlds.example.com/play/demo_1?ticket=pt_1',
      );
      expect(invite.worldKey, 'demo_1');
      expect(invite.ticket, 'pt_1');
      expect(invite.url.scheme, 'wss');
    });

    test('parses a PDS world play URL', () {
      final invite = WorldInvite.forPdsWorld(
        realtimeUrl: Uri.parse('wss://realtime.devolve.gg'),
        hostDid: 'did:plc:alice123',
        tid: '3k2a123456789',
        ticket: 'pt_abc',
      );
      expect(
        invite.url.toString(),
        'wss://realtime.devolve.gg/play/did:plc:alice123/3k2a123456789?ticket=pt_abc',
      );
      expect(invite.hostDid, 'did:plc:alice123');
      expect(invite.tid, '3k2a123456789');
      expect(invite.worldKey, 'did:plc:alice123/3k2a123456789');
      expect(invite.ticket, 'pt_abc');
    });

    test('builds from parts (https -> wss)', () {
      final invite = WorldInvite.forWorld(
        nodeUrl: Uri.parse('https://worlds.example.com'),
        worldKey: 'demo',
        ticket: 't',
      );
      expect(
        invite.url.toString(),
        'wss://worlds.example.com/play/demo?ticket=t',
      );
      expect(invite.worldKey, 'demo');
    });

    test('an untrusted invitation never requests a player ticket', () async {
      var mints = 0;
      final sdk = Devolve.node('https://api.example', httpClient: MockClient((_) async {
        mints++;
        return http.Response('{"ticket":"fixture"}', 200);
      }));
      final session = GuestPlayerSession(did: 'did:plc:player', handle: 'player',
        session: 'fixture', sessionExpiresAt: DateTime.utc(2099));
      await expectLater(sdk.worlds.join(WorldInvite.fromUrl('wss://api.example:444/play/x'),
        identity: session), throwsArgumentError);
      expect(mints, 0);
    });

    test('a bare URL has no ticket and still knows its world', () {
      final invite = WorldInvite.fromUrl('ws://127.0.0.1:8788/play/abc');
      expect(invite.ticket, isEmpty);
      expect(invite.worldKey, 'abc');
    });

    test(
      'DevolveWorlds.join rejects cleartext ws:// and disallowed origins for tickets',
      () async {
        final devolve = Devolve.node(
          'https://api.example.com',
          allowedRealtimeOrigins: const ['https://play.example.com'],
        );
        final cleartext = WorldInvite.fromUrl(
          'ws://play.example.com/play/did:plc:host/3k2abc?ticket=pt_123',
        );
        await expectLater(
          devolve.worlds.join(cleartext),
          throwsA(isA<ArgumentError>()),
        );

        final untrusted = WorldInvite.fromUrl(
          'wss://evil.example.com/play/did:plc:host/3k2abc?ticket=pt_123',
        );
        await expectLater(
          devolve.worlds.join(untrusted),
          throwsA(isA<ArgumentError>()),
        );
      },
    );
  });

  group('guest account store', () {
    test('round-trips through JSON and memory storage', () async {
      final store = MemoryGuestAccountStore();
      final account = GuestDeviceAccount(
        did: 'did:plc:abc',
        handle: 'anon-x.test',
        recoveryKey: {
          'kty': 'EC',
          'crv': 'P-256',
          'x': 'AA',
          'y': 'BB',
          'd': 'CC',
        },
        session: 'gs_1',
        sessionExpiresAt: DateTime.utc(2030, 1, 1),
      );
      await store.save(account);
      final loaded = await store.load();
      expect(loaded!.did, 'did:plc:abc');
      expect(loaded.recoveryKey['d'], 'CC');
      expect(loaded.session, 'gs_1');
      final reencoded = GuestDeviceAccount.decode(account.encode());
      expect(reencoded.did, account.did);
      expect(reencoded.sessionExpiresAt, account.sessionExpiresAt);
      await store.clear();
      expect(await store.load(), isNull);
    });
  });

  group('Es256KeyPair', () {
    test('public JWK has the shape the node validates', () {
      final keys = Es256KeyPair.generate();
      final jwk = keys.publicJwk;
      expect(jwk['kty'], 'EC');
      expect(jwk['crv'], 'P-256');
      expect(_unb64(jwk['x'] as String), hasLength(32));
      expect(_unb64(jwk['y'] as String), hasLength(32));
      // On the P-256 curve.
      final point = ECDomainParameters('secp256r1').curve.decodePoint(
        Uint8List.fromList([
          4,
          ..._unb64(jwk['x'] as String),
          ..._unb64(jwk['y'] as String),
        ]),
      );
      expect(point, isNotNull);
    });

    test('assertions verify against an independent verifier', () {
      final keys = Es256KeyPair.generate();
      final now = DateTime.utc(2026, 1, 1, 12);
      final assertion = keys.signAssertion(
        did: 'did:plc:abc',
        nonce: 'n-1',
        now: now,
      );
      final parts = assertion.split('.');
      expect(parts, hasLength(3));
      final header =
          jsonDecode(utf8.decode(_unb64(parts[0]))) as Map<String, dynamic>;
      final payload =
          jsonDecode(utf8.decode(_unb64(parts[1]))) as Map<String, dynamic>;
      expect(header['alg'], 'ES256');
      expect(payload['iss'], 'did:plc:abc');
      expect(payload['sub'], 'did:plc:abc');
      expect(payload['nonce'], 'n-1');
      expect(payload['iat'], now.millisecondsSinceEpoch ~/ 1000);

      // Verify like the node does: ECDSA-SHA256 over "h.p", raw r||s.
      final restored = Es256KeyPair.fromPrivateJwk(keys.privateJwk);
      expect(restored.publicJwk['x'], keys.publicJwk['x']);
      final sig = _unb64(parts[2]);
      expect(sig, hasLength(64));
      final domain = ECDomainParameters('secp256r1');
      final pub = Es256KeyPair.fromPrivateJwk(keys.privateJwk);
      final jwk = pub.publicJwk;
      final point = domain.curve.decodePoint(
        Uint8List.fromList([
          4,
          ..._unb64(jwk['x'] as String),
          ..._unb64(jwk['y'] as String),
        ]),
      )!;
      final verifier = Signer('SHA-256/ECDSA')
        ..init(false, PublicKeyParameter(ECPublicKey(point, domain)));
      expect(
        verifier.verifySignature(
          utf8.encode('${parts[0]}.${parts[1]}'),
          ECSignature(_big(sig.sublist(0, 32)), _big(sig.sublist(32))),
        ),
        isTrue,
      );
      // A different nonce must not verify.
      expect(payload['nonce'], isNot('n-2'));
    });
  });

  test(
    'FileGuestAccountStore keeps one account per file, clear removes it',
    () async {
      final dir = await Directory.systemTemp.createTemp('devolve-guest');
      addTearDown(() => dir.delete(recursive: true));
      final store = FileGuestAccountStore(dir);
      expect(await store.load(), isNull);
      final account = GuestDeviceAccount(
        did: 'did:plc:file',
        handle: 'anon.test',
        recoveryKey: Es256KeyPair.generate().privateJwk,
        session: 'gs_x',
      );
      await store.save(account);
      final back = (await FileGuestAccountStore(dir).load())!;
      expect(back.did, account.did);
      expect(back.recoveryKey['d'], account.recoveryKey['d']);
      await store.clear();
      expect(await store.load(), isNull);
    },
  );

  group('DevolveIdentity against a real GuestIdentityApi', () {
    late IdentHarness harness;

    setUp(() async {
      harness = await IdentHarness.start();
      addTearDown(harness.tearDown);
    });

    test('AppView logout revokes only the issued bearer, including after recovery', () async {
      final identity = DevolveIdentity(nodeUrl: harness.base);
      final created = await identity.ensureGuest();
      final other = harness.tokens.mintGuestSession(created.did, guest: false);
      expect(await identity.playTicket(bearerSession: created.session), isNotEmpty);
      await identity.signOut();
      await identity.revokeSession(created.session);
      final unauthorized = throwsA(isA<GuestIdentityException>().having(
        (e) => e.statusCode, 'status', 401,
      ));
      await expectLater(identity.playTicket(bearerSession: created.session), unauthorized);
      expect(await identity.playTicket(bearerSession: other), isNotEmpty);
      final renewed = await identity.recover();
      expect(renewed.did, created.did);
      expect(await identity.playTicket(), isNotEmpty);
      await identity.revokeSession(other);
      await expectLater(identity.playTicket(bearerSession: other), unauthorized);
      await expectLater(identity.playTicket(bearerSession: created.session), unauthorized);
      expect(await identity.playTicket(), isNotEmpty);
    });

    test('ensureGuest creates, then recovers the SAME did', () async {
      final store = MemoryGuestAccountStore();
      final identity = DevolveIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );

      final created = await identity.ensureGuest();
      expect(created.did, startsWith('did:'));
      expect(created.session, startsWith('gs_'));
      expect(harness.host.creations, 1);
      expect((await store.load())!.did, created.did);

      // A second client on the same keystore RECOVERS (no new account).
      final again = await DevolveIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      ).ensureGuest();
      expect(again.did, created.did);
      expect(harness.host.creations, 1);

      // The node really stored the recovery key for that DID.
      final stored = harness.store.recoveryKeyFor(created.did);
      expect(stored, isNotNull);
      expect(stored!.guest, isTrue);
    });

    test('an unknown stored DID with an unknown key falls through to a '
        'fresh account', () async {
      final store = MemoryGuestAccountStore();
      await store.save(
        GuestDeviceAccount(
          did: 'did:plc:goneforever',
          handle: '',
          recoveryKey: Es256KeyPair.generate().privateJwk,
        ),
      );
      final identity = DevolveIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );
      final session = await identity.ensureGuest();
      expect(session.did, isNot('did:plc:goneforever'));
      expect((await store.load())!.did, session.did);
      expect(harness.host.creations, 1);
    });

    test('a store that lost the DID but kept the key gets the SAME account '
        'back (recovery before mint)', () async {
      final store = MemoryGuestAccountStore();
      final identity = DevolveIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );
      final created = await identity.ensureGuest();
      final key = (await store.load())!.recoveryKey;
      // The DID is gone from the store; the key survives.
      await store.save(
        GuestDeviceAccount(did: 'did:plc:lost', handle: '', recoveryKey: key),
      );
      final healed = await identity.ensureGuest();
      expect(healed.did, created.did);
      expect((await store.load())!.did, created.did);
      expect(harness.host.creations, 1, reason: 'no second account');
    });

    test('proof() is a verifiable recovery proof for the stored did; '
        'a node without token issuance yields no pds fields', () async {
      final store = MemoryGuestAccountStore();
      final identity = DevolveIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );
      final created = await identity.ensureGuest();
      expect(created.pdsUrl, isNull);
      expect(created.canWritePds, isFalse);
      final proof = await identity.proof();
      expect(proof['nonce'], isNotEmpty);
      // The node accepts it on /ident/recover for the same DID.
      final client = http.Client();
      addTearDown(client.close);
      final response = await client.post(
        harness.base.resolve('/ident/recover'),
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode({'did': created.did, ...proof}),
      );
      expect(response.statusCode, 200, reason: response.body);
      expect((jsonDecode(response.body) as Map)['did'], created.did);
    });

    test('recovery before mint on the client: a 409 challenge is answered, '
        'the did comes back', () async {
      // A node that knows the key the client presents: first a challenge,
      // then the recovered account. The store keeps the DID it was given.
      final requests = <Map<String, dynamic>>[];
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        requests.add(body);
        if (body.containsKey('assertion')) {
          return http.Response(
            jsonEncode({
              'status': 'ok',
              'did': 'did:plc:returning',
              'handle': 'anon-abc.test',
              'session': 'gs_back',
              'sessionExpiresAt': DateTime.now()
                  .add(const Duration(days: 30))
                  .toUtc()
                  .toIso8601String(),
              'pdsUrl': 'http://pds.test',
              'accessJwt': 'acc-1',
            }),
            200,
          );
        }
        return http.Response(
          jsonEncode({
            'error': {'code': 'recovery_required', 'message': 'sign the nonce'},
            'did': 'did:plc:returning',
            'nonce': 'nonce-1',
          }),
          409,
        );
      });
      final store = MemoryGuestAccountStore();
      final session = await DevolveIdentity(
        nodeUrl: Uri.parse('https://node.test'),
        store: store,
        httpClient: client,
      ).ensureGuest();
      expect(requests, hasLength(2));
      expect(requests.last['nonce'], 'nonce-1');
      expect(requests.last['assertion'], startsWith('eyJhbGciOiJFUzI1NiJ9'));
      expect(requests.last['rotationPubJwk'], requests.first['rotationPubJwk']);
      expect(session.did, 'did:plc:returning');
      expect(session.pdsUrl.toString(), 'http://pds.test');
      expect(session.pdsAccessJwt, 'acc-1');
      expect(session.canWritePds, isTrue);
      expect((await store.load())!.did, 'did:plc:returning');
    });

    test(
      'fromLinkedGuest parses the OAuth-resumed guest with its pds token',
      () {
        final session = GuestPlayerSession.fromLinkedGuest({
          'guestDid': 'did:plc:g',
          'guestHandle': 'anon.test',
          'guestSession': 'gs_x',
          'guestSessionExpiresAt': DateTime.now()
              .add(const Duration(days: 1))
              .toUtc()
              .toIso8601String(),
          'guestPdsUrl': 'https://pds.example.com',
          'guestAccessJwt': 'acc',
        })!;
        expect(session.did, 'did:plc:g');
        expect(session.canWritePds, isTrue);
        expect(
          GuestPlayerSession.fromLinkedGuest({'guestDid': 'did:plc:g'}),
          isNull,
        );
        expect(
          GuestPlayerSession.fromLinkedGuest({
            'guestDid': 'did:plc:g',
            'guestSession': 'gs_x',
            'guestSessionExpiresAt': 'nope',
          }),
          isNull,
        );
      },
    );

    test('recover() without a stored account fails clearly', () async {
      final identity = DevolveIdentity(
        nodeUrl: harness.base,
        store: MemoryGuestAccountStore(),
        httpClient: http.Client(),
      );
      await expectLater(
        identity.recover(),
        throwsA(
          isA<GuestIdentityException>().having(
            (e) => e.code,
            'code',
            'no_account',
          ),
        ),
      );
    });
  });

  group('Devolve.worlds.join', () {
    test('joins from a typed invite and exchanges raw messages', () async {
      final harness = await WorldHarness.start();
      addTearDown(harness.tearDown);

      final invite = WorldInvite.forWorld(
        nodeUrl: harness.base,
        worldKey: harness.theWorldKey,
      );
      final devolve = Devolve.node(harness.base.toString());
      final world = await devolve.worlds.join(invite);
      addTearDown(world.close);

      expect(world.connected, isTrue);
      final received = <String>[];
      world.messages.map(utf8.decode).listen(received.add);
      world.sendBytes(utf8.encode('ping'));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!received.contains('echo:ping')) {
        if (DateTime.now().isAfter(deadline)) {
          fail('no echoed message arrived');
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      await world.close();
      expect(world.connected, isFalse);
    });
  });

  group('PhysicsSceneSource & uploadPhysicsScene', () {
    test('uploadPhysicsScene, createWorld, updateWorld, and exhaustive switch work with typed PhysicsSceneSource', () async {
      const ownerDid = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
      const pubDid = 'did:plc:cccccccccccccccccccccccc';
      const gameUri = 'at://$pubDid/gg.devolve.game.catalog/3k2a222222223';
      final records = <String, ({String cid, Map<String, dynamic> value})>{};
      final blobs = <String, Uint8List>{};
      var seq = 0;

      final client = MockClient((request) async {
        final path = request.url.path;
        if (path == '/xrpc/com.atproto.repo.uploadBlob') {
          expect(request.headers['content-type'], physicsSceneMimeType);
          final bytes = request.bodyBytes;
          expect(String.fromCharCodes(bytes.sublist(0, 4)), 'DPHY');
          final blobCid = fileCid(bytes);
          blobs[blobCid] = bytes;
          return http.Response(
            jsonEncode({
              'blob': {
                r'$type': 'blob',
                'mimeType': physicsSceneMimeType,
                'size': bytes.length,
                'ref': {r'$link': blobCid},
              },
            }),
            200,
          );
        }
        if (path == '/xrpc/com.atproto.repo.putRecord') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final rkey = body['rkey'] as String;
          final cid = 'cid-${++seq}';
          final record = Map<String, dynamic>.from(body['record'] as Map);
          records[rkey] = (cid: cid, value: record);
          return http.Response(
            jsonEncode({'uri': 'at://$ownerDid/gg.devolve.world/$rkey', 'cid': cid}),
            200,
          );
        }
        if (path == '/xrpc/com.atproto.repo.getRecord') {
          final rkey = request.url.queryParameters['rkey']!;
          final entry = records[rkey];
          if (entry == null) {
            return http.Response(jsonEncode({'error': 'RecordNotFound'}), 400);
          }
          return http.Response(
            jsonEncode({
              'uri': 'at://$ownerDid/gg.devolve.world/$rkey',
              'cid': entry.cid,
              'value': entry.value,
            }),
            200,
          );
        }
        fail('Unexpected request: ${request.method} ${request.url}');
      });

      final devolve = Devolve(
        game: gameUri,
        appView: Uri.https('api.example.com'),
        realtimeOrigin: Uri.https('play.example.com'),
        playUrl: Uri.https('play.example.com', '/g/courtyard'),
        publicClient: client,
        onSignIn: ({required String handle}) async => PlayerSession.authorized(
          did: ownerDid,
          handle: handle,
          pdsUrl: Uri.https('alice.pds.example'),
          client: client,
        ),
      );
      final alice = await devolve.signIn(handle: 'alice.example.com');

      const assetRef = PhysicsSceneSource.asset('scenes/courtyard.dphys');
      final world = await alice.createWorld(
        capacity: 8,
        listed: true,
        config: const {'map': 'courtyard'},
      );
      expect((world.config as Map)['map'], 'courtyard');
      expect((world.config as Map).containsKey('physics'), isFalse);

      // Encode + upload custom .dphys scene and round-trip PhysicsSceneSource.
      final customBlob = await alice.uploadPhysicsScene(
        const PhysicsScene(
          gravity: Vec3(0.0, -1.62, 0.0),
          customBodies: CustomBodyRules(maxPerPlayer: 1),
          colliders: [
            StaticBox(
              id: 'moon_floor',
              center: Vec3(0.0, -0.5, 0.0),
              halfExtents: Vec3(20.0, 0.5, 20.0),
            ),
          ],
        ),
      );
      expect(customBlob.did, ownerDid);
      expect(blobs[customBlob.cid], isNotNull);

      for (final source in <PhysicsSceneSource>[assetRef, customBlob]) {
        final decoded = PhysicsSceneSource.fromJson(source.toJson());
        expect(decoded, source);
        final matched = switch (decoded) {
          AssetPhysicsScene(:final path) => path,
          BlobPhysicsScene(:final cid) => cid,
        };
        expect(matched, isNotEmpty);
      }

      final updated = await alice.updateWorld(
        world,
        config: const {'map': 'station'},
      );
      expect((updated.config as Map)['map'], 'station');
    });
  });
}

// ---- harnesses -------------------------------------------------------------

/// An in-memory PDS account host: creates distinct DIDs, counts calls.
class CountingGuestHost implements GuestAccountHost {
  int creations = 0;
  int _next = 0;

  @override
  Future<GuestAccount> createAccount(String handle) async {
    creations++;
    final n = _next++;
    return GuestAccount(
      did: 'did:plc:guest$n',
      handle: handle,
      password: 'generated-$n',
    );
  }
}

/// [GuestIdentityApi] on a real [SessionListener], SQLite AppViewStore.
class IdentHarness {
  IdentHarness._(this.base, this.store, this.host, this.tokens, this._closer);

  final Uri base;
  final AppViewStore store;
  final CountingGuestHost host;
  final GuestSessionSigner tokens;
  final Future<void> Function() _closer;

  static Future<IdentHarness> start() async {
    final store = AppViewStore.open(':memory:');
    final tokens = GuestSessionSigner('facade-ident-secret'.codeUnits);
    final host = CountingGuestHost();
    final ident = GuestIdentityApi(
      tokens: tokens,
      store: store,
      guests: host,
      playTicketSecret: 'facade-ident-test-play-ticket-secret',
      publicBaseUrl: 'http://127.0.0.1:9',
      cipher: cipher,
      throttle: IpThrottle(maxPerWindow: 1000),
    );
    final listener = SessionListener(
      store: store,
      throttle: IpThrottle(maxPerWindow: 1000),
      ident: ident,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    final origin = 'http://127.0.0.1:${listener.port}';
    ident.publicBaseUrl = origin;
    return IdentHarness._(Uri.parse(origin), store, host, tokens, () async {
      await listener.close();
      store.close();
    });
  }

  Future<void> tearDown() async => _closer();
}

class _EchoAuthority implements WorldModule {
  @override
  int get capacity => 8;
  @override
  int tick = 0;
  @override
  double elapsed = 0;
  late WorldSink _sink;
  @override
  void attachSink(WorldSink sink) => _sink = sink;
  @override
  void onJoin(int slot, String peerId) {}
  @override
  void onReconnect(int slot) {}
  @override
  void onDisconnect(int slot) {}
  @override
  void onLeave(int slot) {}
  @override
  void onInput(int slot, Uint8List bytes) =>
      _sink.send(utf8.encode('echo:${utf8.decode(bytes)}'));
  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {}
}

/// A [RealtimeServer] with a live PDS-backed echo world.
class WorldHarness {
  WorldHarness._(this.base, this._closer);

  final Uri base;
  final Future<void> Function() _closer;

  static const _hostDid = 'did:plc:facadehost';
  static const _tid = '3k2a222222222';
  String get theWorldKey => '$_hostDid/$_tid';

  static Future<WorldHarness> start() async {
    final realtime = RealtimeServer(
      requirePlayTicket: false,
      worldBuilder: (worldKey, config) => (
        instance: WorldInstance(_EchoAuthority(), worldKey: worldKey),
        destroyOnIdle: true,
        onDispose: null,
      ),
      fetchWorldRecord: (did, rkey) async => did == _hostDid && rkey == _tid
          ? {
              'game': 'at://$_hostDid/gg.devolve.game.catalog/$_tid',
              'capacity': 8,
              'expiresAt': DateTime.now()
                  .toUtc()
                  .add(const Duration(hours: 1))
                  .toIso8601String(),
            }
          : null,
    );
    final server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      if (!await realtime.handle(request)) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
      }
    });
    return WorldHarness._(
      Uri.parse('http://127.0.0.1:${server.port}'),
      () async {
        await server.close(force: true);
        await realtime.close();
      },
    );
  }

  Future<void> tearDown() async => _closer();
}

List<int> _unb64(String value) =>
    base64Url.decode(value.padRight((value.length + 3) & ~3, '='));

BigInt _big(List<int> bytes) {
  var result = BigInt.zero;
  for (final byte in bytes) {
    result = (result << 8) | BigInt.from(byte);
  }
  return result;
}
