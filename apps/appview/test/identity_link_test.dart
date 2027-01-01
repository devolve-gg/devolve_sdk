import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';

import 'package:atproto_identity/atproto_identity.dart';
import 'package:devolve_atproto/player_service_auth.dart';
import 'package:devolve_node/src/ident/player_service_auth.dart';
import 'package:did_plc/did_plc.dart';
import 'package:http/http.dart' as http;
import 'package:devolve_core/devolve_core.dart' show Es256KeyPair;
import 'package:devolve_node/devolve_node.dart';
import 'package:test/test.dart';

import 'ident_test.dart' show FakePds;

/// Identity linking (docs/identity.md → "Signing in with Bluesky",
/// linking option 1 — the auth shortcut): a verified bluesky DID ↔
/// guest DID mapping in the platform store, proven either by the
/// device recovery key in-session or by the OAuth identity alone for
/// a new-browser relink; signing in then resumes the guest DID with a
/// minted `gs_` session. Includes the multi-connection SQLite race
/// (the same one-winner contract as claims) and the provider's merge
/// seam.
Future<void> main() async {
  test('PDS service authorization verifies both signing curves before play and guest linking', () async {
    final first = CryptoKey.generate(KeyType.secp256k1);
    final second = CryptoKey.generate(KeyType.p256);
    const alice = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
    const bob = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
    final resolver = _ServiceKeys({alice: first, bob: second});
    final node = await LinkNode.start(serviceResolver: resolver);
    addTearDown(node.stop);
    const aud = 'did:web:appview.example.test';
    final document = await node.get('/.well-known/did.json');
    expect(jsonDecode(document.body)['id'], aud);
    final expiry = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60;
    Future<http.Response> exchange(
      CryptoKey key, {
      bool publisher = false,
      String did = alice,
      String audience = aud,
      String lxm = playerSessionMethod,
      int? exp,
      String? jti = 'test-jti',
      String? alg,
      String typ = 'JWT',
    }) {
      String encode(Object value) => base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
      final header = encode({'alg': alg ?? (key.type == KeyType.p256 ? 'ES256' : 'ES256K'), 'typ': typ});
      final claims = encode({'iss': did, 'aud': audience, 'lxm': lxm, 'exp': exp ?? expiry, 'jti': ?jti});
      final input = '$header.$claims';
      final signature = const PlcSigner().signBytes(utf8.encode(input), key);
      return node.post(publisher ? '/ident/publisher-service-auth' : '/ident/service-auth', {}, bearer: '$input.$signature');
    }
    for (final response in [
      await exchange(first, audience: 'did:web:elsewhere.test'),
      await exchange(first, audience: '$aud#other'),
      await exchange(first, lxm: 'gg.devolve.auth.differentMethod'),
      await exchange(first, exp: expiry - 120),
      await exchange(first, exp: expiry + 120),
      await exchange(first, jti: null),
      await exchange(first, alg: 'ES256'),
      await exchange(first, typ: 'at+jwt'),
      await exchange(second),
    ]) {
      expect(response.statusCode, 401);
    }
    final winning = await Future.wait([exchange(first), exchange(first)]);
    expect(winning.map((r) => r.statusCode), unorderedEquals([200, 401]));
    final session = jsonDecode(winning.singleWhere((r) => r.statusCode == 200).body)['session'] as String;
    final other = await exchange(second, did: bob, audience: '$aud#devolve');
    expect(other.statusCode, 200);
    expect(jsonDecode(other.body)['did'], bob);
    expect(resolver.lookups, 2);
    const route = '/v1/publisher/realtime';
    expect((await node.get(route,bearer:session)).statusCode,401);
    expect((await exchange(first,publisher:true,jti:'player-only')).statusCode,401);
    final issued = await exchange(first,publisher:true,jti:'publisher',lxm:'gg.devolve.auth.createPublisherSession');
    expect(issued.statusCode,200);
    final publisherToken = jsonDecode(issued.body)['session'] as String;
    expect(publisherToken, matches(RegExp(r'^pub_[A-Za-z0-9_-]{43}$')));
    expect((await node.get(route,bearer:publisherToken)).statusCode,200);
    expect((await node.post('/ident/hosted-publisher',{},bearer:publisherToken)).statusCode,401);
    for (var i = 0; i < 2; i++) {
      final result = await http.delete(Uri.parse('http://127.0.0.1:${node.listener.port}/v1/publisher/session'),headers:{'Authorization':'Bearer $publisherToken'});
      expect(result.statusCode,200);
    }
    expect((await node.get(route,bearer:publisherToken)).statusCode,401);
    expect((await node.post('/ident/play-ticket', {'hostDid': bob, 'tid': 'world'}, bearer: session)).statusCode, 200);

    final guest = await node.createGuest();
    final nonce = await node.fetchNonce(guest.did);
    final proof = await node.post('/ident/link', {
      'guestDid': guest.did,
      'permanentDid': alice,
      'nonce': nonce,
      'assertion': guest.keys.signAssertion(
        did: guest.did, nonce: nonce, now: DateTime.now().toUtc(),
        audience: node.ident.publicBaseUrl, purpose: 'link',
      ),
    }, bearer: session);
    expect(proof.statusCode, 200, reason: proof.body);
    expect(jsonDecode(proof.body)['guestDid'], guest.did);
    expect((await node.post('/ident/logout', {}, bearer: session)).statusCode, 200);
    expect((await node.get('/ident/link', bearer: session)).statusCode, 401);
    expect((await node.post('/ident/play-ticket', {}, bearer: session)).statusCode, 401);
  });
  test('play tickets respect new blocks on the player or host', () async {
    const player = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
    const host = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';
    final node = await LinkNode.start();
    addTearDown(node.stop);
    final session = node.tokens.mintGuestSession(player);
    Future<int> issue() async {
      final result = await node.post(
        '/ident/play-ticket',
        {'hostDid': host, 'tid': 'world'},
        bearer: session,
      );
      return result.statusCode;
    }

    expect(await issue(), 200);
    for (final did in [host, player]) {
      node.store.setModerationBlock(kind: 'did', target: did);
      expect(await issue(), 403);
      node.store.removeModerationBlock(kind: 'did', target: did);
      expect(await issue(), 200);
    }
  });

  group('AppViewStore identity links', () {
    late AppViewStore store;

    setUp(() {
      store = AppViewStore.open(':memory:');
      addTearDown(store.close);
    });

    void seedGuest(AppViewStore s, String did) {
      s.addRecoveryKey(StoredRecoveryKey(
        did: did,
        pubkeyHash: 'hash-$did',
        pubkeyJwk: const {'kty': 'EC', 'crv': 'P-256', 'x': 'x', 'y': 'y'},
        guest: true,
        createdAt: DateTime.now().toUtc(),
      ));
      s.upsertGuestCredential(StoredGuestCredential(
        did: did,
        handle: 'anon-${did.split(':').last}.pds.test',
        password: 'enc-pw',
        refreshToken: 'enc-rt',
        createdAt: DateTime.now().toUtc(),
      ));
    }

    test('link, lookup both directions', () {
      seedGuest(store, 'did:plc:g1');
      final result = store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:g1', via: 'device_key');
      expect(result.ok, isTrue);
      expect(store.identityLinkFor('did:plc:blue')!.guestDid, 'did:plc:g1');
      expect(store.identityLinkOfGuest('did:plc:g1')!.blueskyDid,
          'did:plc:blue');
      expect(store.identityLinkFor('did:plc:other'), isNull);
    });

    test('re-pointing retires the old row, keeps history', () {
      seedGuest(store, 'did:plc:g1');
      seedGuest(store, 'did:plc:g2');
      store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:g1', via: 'device_key');
      final again = store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:g2', via: 'device_key');
      expect(again.ok, isTrue);
      expect(store.identityLinkFor('did:plc:blue')!.guestDid, 'did:plc:g2');
      // The old guest is unlinked but its row (records, history) is
      // never deleted — retired, not removed.
      expect(store.identityLinkOfGuest('did:plc:g1'), isNull);
      expect(store.identityLinkHistoryCount(), 2);
    });

    test('oauth_relink is rejected; device_key may move a guest', () {
      seedGuest(store, 'did:plc:g1');
      store.linkIdentity(
          blueskyDid: 'did:plc:b1', guestDid: 'did:plc:g1', via: 'device_key');
      final refused = store.linkIdentity(
          blueskyDid: 'did:plc:b2', guestDid: 'did:plc:g1', via: 'oauth_relink');
      expect(refused.ok, isFalse);
      expect(refused.code, 'invalid_via');
      // Both sides consented via device proof: the guest may move.
      final moved = store.linkIdentity(
          blueskyDid: 'did:plc:b2', guestDid: 'did:plc:g1', via: 'device_key');
      expect(moved.ok, isTrue);
      expect(store.identityLinkOfGuest('did:plc:g1')!.blueskyDid, 'did:plc:b2');
      expect(store.identityLinkFor('did:plc:b1'), isNull);
    });

    test('non-guest DIDs (missing recovery_keys or guest_credentials) are rejected', () {
      final noRows = store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:admin', via: 'device_key');
      expect(noRows.ok, isFalse);
      expect(noRows.code, 'not_guest');

      // Only recovery_keys, no guest_credentials.
      store.addRecoveryKey(StoredRecoveryKey(
        did: 'did:plc:partial',
        pubkeyHash: 'hash-partial',
        pubkeyJwk: const {'kty': 'EC', 'crv': 'P-256', 'x': 'x', 'y': 'y'},
        guest: true,
        createdAt: DateTime.now().toUtc(),
      ));
      final partial = store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:partial', via: 'device_key');
      expect(partial.ok, isFalse);
      expect(partial.code, 'not_guest');
    });

    test('invalid via is rejected', () {
      final result = store.linkIdentity(
          blueskyDid: 'a', guestDid: 'b', via: 'telepathy');
      expect(result.ok, isFalse);
      expect(result.code, 'invalid_via');
    });
  });

  group('two connections racing links (one file, isolates)', () {
    test('same bluesky DID, different guests: exactly one active link',
        () async {
      final dir = await Directory.systemTemp.createTemp('link-race-');
      addTearDown(() => dir.delete(recursive: true));
      final dbPath = '${dir.path}/race.db';
      final seed = AppViewStore.open(dbPath);
      for (final did in ['did:plc:g0', 'did:plc:g1']) {
        seed.addRecoveryKey(StoredRecoveryKey(
          did: did,
          pubkeyHash: 'hash-$did',
          pubkeyJwk: const {'kty': 'EC', 'crv': 'P-256', 'x': 'x', 'y': 'y'},
          guest: true,
          createdAt: DateTime.now().toUtc(),
        ));
        seed.upsertGuestCredential(StoredGuestCredential(
          did: did,
          handle: 'anon-${did.split(':').last}.pds.test',
          password: 'enc-pw',
          refreshToken: 'enc-rt',
          createdAt: DateTime.now().toUtc(),
        ));
      }
      seed.close();

      final outcomes = await Future.wait([
        for (var worker = 0; worker < 2; worker++)
          Isolate.run(() => _raceLink(dbPath, worker)),
      ]);

      final store = AppViewStore.open(dbPath);
      addTearDown(store.close);
      // BEGIN IMMEDIATE serializes the retire+insert pairs: both calls
      // may legitimately succeed (a later device-key link re-points the
      // bluesky DID), but there is NEVER more than one active row per
      // side, and the history keeps every row.
      final link = store.identityLinkFor('did:plc:blue')!;
      expect(
          link.guestDid == 'did:plc:g0' || link.guestDid == 'did:plc:g1', isTrue);
      expect(store.identityLinkOfGuest(link.guestDid)!.blueskyDid,
          'did:plc:blue');
      expect(store.identityLinkHistoryCount(), 2);
      expect(store.historyRowsWhereActive(), 1, reason: '$outcomes');
    });

    test('guest raced by two bluesky DIDs: one winner (device_key moves it)',
        () async {
      final dir = await Directory.systemTemp.createTemp('link-race-');
      addTearDown(() => dir.delete(recursive: true));
      final dbPath = '${dir.path}/race.db';
      final seed = AppViewStore.open(dbPath);
      seed.addRecoveryKey(StoredRecoveryKey(
        did: 'did:plc:shared',
        pubkeyHash: 'hash-shared',
        pubkeyJwk: const {'kty': 'EC', 'crv': 'P-256', 'x': 'x', 'y': 'y'},
        guest: true,
        createdAt: DateTime.now().toUtc(),
      ));
      seed.upsertGuestCredential(StoredGuestCredential(
        did: 'did:plc:shared',
        handle: 'anon-shared.pds.test',
        password: 'enc-pw',
        refreshToken: 'enc-rt',
        createdAt: DateTime.now().toUtc(),
      ));
      seed.close();

      await Future.wait([
        for (var worker = 0; worker < 2; worker++)
          Isolate.run(() => _raceLink(dbPath, worker, raceGuest: true)),
      ]);

      final store = AppViewStore.open(dbPath);
      addTearDown(store.close);
      // The shared guest ends up owned by exactly one bluesky DID; the
      // loser's row (whichever committed first) was retired, not lost.
      final link = store.identityLinkOfGuest('did:plc:shared')!;
      expect(
          link.blueskyDid == 'did:plc:blue0' || link.blueskyDid == 'did:plc:blue1',
          isTrue);
      expect(store.identityLinkOfGuest(link.guestDid)!.blueskyDid,
          link.blueskyDid);
      expect(store.identityLinkHistoryCount(), 2);
      expect(store.historyRowsWhereActive(), 1);
    });
  });

  group('/ident/link routes against a real listener', () {
    late LinkNode node;

    setUp(() async {
      node = await LinkNode.start();
      addTearDown(node.stop);
    });

    test('disabled node answers 503', () async {
      final off = await LinkNode.start(linkEnabled: false);
      addTearDown(off.stop);
      final response = await off.post('/ident/link', {'guestDid': 'did:plc:g'});
      expect(response.statusCode, 503);
      expect(response.body, contains('linking_disabled'));
    });

    test('no ps_ session -> 401; invalid ps_ -> 401', () async {
      var response = await node.post('/ident/link', {'guestDid': 'did:plc:g'});
      expect(response.statusCode, 401);
      response = await node.post('/ident/link', {'guestDid': 'did:plc:g'},
          bearer: 'ps_forged');
      expect(response.statusCode, 401);
    });

    test('device-key proof links and resumes the guest', () async {
      final guest = await node.createGuest();
      final bluesky = 'did:plc:blue';

      // 1. A recovery nonce + assertion for the guest DID.
      final nonce = await node.fetchNonce(guest.did);
      final assertion = guest.keys.signAssertion(
          did: guest.did,
          nonce: nonce,
          now: DateTime.now().toUtc(),
          audience: node.ident.publicBaseUrl,
          purpose: 'link');

      // 2. Link with a ps_ session for the bluesky DID.
      final ps = node.panelSession(bluesky);
      var response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'permanentDid': 'did:plc:wrong',
        'nonce': nonce,
        'assertion': assertion,
      }, bearer: ps);
      expect(response.statusCode, 403);
      expect(response.body, contains('account_mismatch'));
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'permanentDid': bluesky,
        'nonce': nonce,
        'assertion': assertion,
      }, bearer: ps);
      expect(response.statusCode, 200, reason: response.body);
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['via'], 'device_key');
      expect(body['blueskyDid'], bluesky);
      expect(body['guestDid'], guest.did);
      // The same response already resumes the guest: a gs_ session.
      expect(body['guestSession'], startsWith('gs_'));
      expect(body['guestDid'], guest.did);
      final check = node.tokens.verifyGuestSession(body['guestSession'] as String,
          now: DateTime.now().toUtc());
      expect(check.ok, isTrue);
      expect(check.session!.did, guest.did);

      // 3. GET shows the link to the signed-in bluesky.
      response = await node.get('/ident/link', bearer: ps);
      expect(response.statusCode, 200);
      final shown = jsonDecode(response.body) as Map<String, dynamic>;
      expect(shown['blueskyDid'], bluesky);
      expect((shown['link'] as Map)['guestDid'], guest.did);

      // 4. resumeLinkedGuest is the same mint the panel flow merges.
      final resumed = await node.ident.resumeLinkedGuest(bluesky);
      expect(resumed!['guestSession'], startsWith('gs_'));
      expect(resumed['guestHandle'], guest.handle);
    });

    test('a wrong nonce is refused without wiping legitimate pending nonces', () async {
      final guest = await node.createGuest();
      final nonce = await node.fetchNonce(guest.did);
      final signed = guest.keys.signAssertion(
          did: guest.did,
          nonce: nonce,
          now: DateTime.now().toUtc(),
          audience: node.ident.publicBaseUrl,
          purpose: 'link');
      var response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': 'forged-nonce',
        'assertion': signed,
      }, bearer: node.panelSession('did:plc:blue'));
      expect(response.statusCode, 403);
      expect(response.body, contains('invalid_nonce'));

      // The legitimate pending nonce was NOT wiped by the forged attempt,
      // so the real holder can still complete linking once…
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': nonce,
        'assertion': signed,
      }, bearer: node.panelSession('did:plc:blue'));
      expect(response.statusCode, 200, reason: response.body);

      // …and once consumed, that nonce cannot be replayed.
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': nonce,
        'assertion': signed,
      }, bearer: node.panelSession('did:plc:blue2'));
      expect(response.statusCode, 403);

      // And a fresh challenge + assertion links fine.
      final fresh = await node.fetchNonce(guest.did);
      final resigned = guest.keys.signAssertion(
          did: guest.did,
          nonce: fresh,
          now: DateTime.now().toUtc(),
          audience: node.ident.publicBaseUrl,
          purpose: 'link');
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': fresh,
        'assertion': resigned,
      }, bearer: node.panelSession('did:plc:blue'));
      expect(response.statusCode, 200, reason: response.body);

      // And that consumed nonce is dead for a replay.
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': fresh,
        'assertion': resigned,
      }, bearer: node.panelSession('did:plc:blue2'));
      expect(response.statusCode, 403);
    });

    test('proof-less relink is rejected even when already linked; re-pointing requires new guest device_key proof',
        () async {
      final g1 = await node.createGuest();
      final g3 = await node.createGuest();
      final blue1 = 'did:plc:blue1';

      // No link yet: proof required.
      var response = await node
          .post('/ident/link', {'guestDid': g1.did}, bearer: node.panelSession(blue1));
      expect(response.statusCode, 403);
      expect(response.body, contains('proof_required'));

      // Link blue1 -> g1 with the device key.
      await node.linkWithDeviceKey(blue1, g1);

      // Even when already linked, proof-less relink is rejected.
      response = await node
          .post('/ident/link', {'guestDid': g3.did}, bearer: node.panelSession(blue1));
      expect(response.statusCode, 403);
      expect(response.body, contains('proof_required'));

      // Re-pointing succeeds when presenting g3's valid device-key proof.
      response = await node.linkWithDeviceKey(blue1, g3);
      expect(response.statusCode, 200, reason: response.body);
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['via'], 'device_key');
      expect(body['guestSession'], startsWith('gs_'));
      expect(body['guestDid'], g3.did);
      // g1 is unlinked now, its row retired (never deleted).
      expect(node.store.identityLinkOfGuest(g1.did), isNull);
    });

    test('validation: guestDid shape, half proof, unknown guest', () async {
      final ps = node.panelSession('did:plc:blue');
      var response =
          await node.post('/ident/link', {'guestDid': 'not-a-did'}, bearer: ps);
      expect(response.statusCode, 400);
      response = await node.post('/ident/link', {
        'guestDid': 'did:plc:g',
        'nonce': 'n',
      }, bearer: ps);
      expect(response.statusCode, 403);
      expect(response.body, contains('proof_required'));
      // Unknown / non-guest DID with a device proof: 404 before nonce use.
      response = await node.post('/ident/link', {
        'guestDid': 'did:plc:unknown',
        'nonce': 'n',
        'assertion': 'x.y.z',
      }, bearer: ps);
      expect(response.statusCode, 404);
    });
  });
}

// ---- helpers ---------------------------------------------------------------

/// One racing worker: links the shared bluesky DID to this worker's
/// guest (or two bluesky DIDs onto one shared guest).
bool _raceLink(String dbPath, int worker, {bool raceGuest = false}) {
  final store = AppViewStore.open(dbPath);
  try {
    return store
        .linkIdentity(
          blueskyDid: raceGuest ? 'did:plc:blue$worker' : 'did:plc:blue',
          guestDid: raceGuest ? 'did:plc:shared' : 'did:plc:g$worker',
          via: 'device_key',
        )
        .ok;
  } finally {
    store.close();
  }
}

/// A node with the identity ladder + linking enabled.
class LinkNode {
  LinkNode._(this.listener, this.store, this.tokens, this.ident, this.pds);

  final SessionListener listener;
  final AppViewStore store;
  final GuestSessionSigner tokens;
  final GuestIdentityApi ident;
  final FakePds pds;

  Uri get base => Uri.parse('http://127.0.0.1:${listener.port}');

  static Future<LinkNode> start({bool linkEnabled = true, IdentityResolver? serviceResolver}) async {
    final pds = FakePds();
    await pds.start();
    final store = AppViewStore.open(':memory:');
    final tokens = GuestSessionSigner('link-test-secret!!'.codeUnits);
    final cipher = CredentialCipher.testKey();
    final ident = GuestIdentityApi(
      tokens: tokens,
      store: store,
      guests: HttpGuestAccountHost(
        pdsUrl: Uri.parse(pds.origin),
        serviceKey: pds.adminPassword,
      ),
      publicBaseUrl: 'http://127.0.0.1:9',
      throttle: IpThrottle(maxPerWindow: 10000),
      cipher: cipher,
      linkEnabled: linkEnabled,
      playTicketSecret: 'fixture-play-ticket-secret',
    );
    final listener = SessionListener(
      store: store,
      throttle: IpThrottle(maxPerWindow: 10000),
      ident: ident,
      playerServiceAuth: serviceResolver == null ? null : PlayerServiceAuth(
        origin: Uri.https('appview.example.test'), store: store, tokens: tokens,
        resolver: serviceResolver,
      ),
    );
    await listener.start(port: 0, address: '127.0.0.1');
    return LinkNode._(listener, store, tokens, ident, pds);
  }

  /// Creates a guest over the real route, keeping the recovery keypair.
  Future<({String did, String handle, Es256KeyPair keys})> createGuest() async {
    final keys = Es256KeyPair.generate();
    final response = await http.post(
      base.replace(path: '/ident/device-account'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'rotationPubJwk': keys.publicJwk}),
    );
    expect(response.statusCode, 200, reason: response.body);
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    return (
      did: body['did'] as String,
      handle: body['handle'] as String,
      keys: keys,
    );
  }

  Future<String> fetchNonce(String did) async {
    final response = await http.get(
      base.replace(path: '/ident/nonce', queryParameters: {'did': did}),
    );
    expect(response.statusCode, 200);
    return (jsonDecode(response.body) as Map<String, dynamic>)['nonce']
        as String;
  }

  /// A real signed ps_ session for [blueskyDid] (we own the node
  /// secret — exactly how the operator mints one in tests).
  String panelSession(String blueskyDid) => tokens.mintGuestSession(
        blueskyDid,
        guest: false,
        now: DateTime.now().toUtc(),
      );

  /// The full device-key link dance.
  Future<http.Response> linkWithDeviceKey(
      String blueskyDid, ({String did, String handle, Es256KeyPair keys}) guest) async {
    final nonce = await fetchNonce(guest.did);
    final assertion = guest.keys.signAssertion(
        did: guest.did,
        nonce: nonce,
        now: DateTime.now().toUtc(),
        audience: ident.publicBaseUrl,
        purpose: 'link');
    return post('/ident/link', {
      'guestDid': guest.did,
      'nonce': nonce,
      'assertion': assertion,
    }, bearer: panelSession(blueskyDid));
  }

  Future<http.Response> post(String path, Map<String, dynamic> body,
          {String? bearer}) =>
      http.post(
        base.replace(path: path),
        headers: {
          'Content-Type': 'application/json',
          if (bearer != null) 'Authorization': 'Bearer $bearer',
        },
        body: jsonEncode(body),
      );

  Future<http.Response> get(String path, {String? bearer}) => http.get(
        base.replace(path: path),
        headers: {
          if (bearer != null) 'Authorization': 'Bearer $bearer',
        },
      );

  Future<void> stop() async {
    await listener.close();
    await pds.stop();
    store.close();
  }
}

final class _ServiceKeys implements IdentityResolver {
  _ServiceKeys(this.keys);
  final Map<String, CryptoKey> keys;
  int lookups = 0;

  @override
  Future<ResolvedIdentity> resolve(String identity) async {
    lookups++;
    return ResolvedIdentity(
      did: identity, pds: 'https://pds.example.test', handle: 'player.example.test',
      signingKey: keys[identity]?.toMultibase(),
    );
  }
}
