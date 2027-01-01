import 'dart:convert';
import 'dart:typed_data';

import 'package:devolve_node/devolve_node.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const _publisher = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _storage = 'did:plc:bbbbbbbbbbbbbbbbbbbbbbbb';

class _AccountHost implements GuestAccountHost {
  int created = 0;
  @override
  Future<GuestAccount> createAccount(String handle) async {
    created++;
    expect(handle, matches(r'^pub-[a-f0-9]{12}\.example\.com$'));
    return GuestAccount(
      did: _storage,
      handle: handle,
      password: 'primary-password',
    );
  }
}

void main() {
  test(
    'hosted publisher is provisioned once and gets scoped tokens on repeat',
    () async {
      final store = AppViewStore.open(':memory:');
      addTearDown(store.close);
      final tokens = GuestSessionSigner(List.filled(32, 7));
      final host = _AccountHost();
      final cipher = CredentialCipher(Uint8List(32));
      final origin = Uri.https('pds.example.com');
      var scoped = 0;
      final mock = MockClient((request) async {
        Map<String, dynamic> session(String type) => {
          'did': _storage,
          'accessJwt': '$type-access',
          'refreshJwt': '$type-refresh',
        };
        final body = switch (request.url.path.split('.').last) {
          'createSession' => () {
            final args = jsonDecode(request.body) as Map;
            expect(args['identifier'], _storage);
            if (args['password'] == 'primary-password') {
              return session('primary');
            }
            expect(args['password'], 'scoped-password');
            return session('scoped-${++scoped}');
          }(),
          'revokeAppPassword' => <String, dynamic>{},
          'createAppPassword' => {'password': 'scoped-password'},
          'refreshSession' => () {
            expect(request.headers['authorization'], 'Bearer scoped-1-refresh');
            return session('scoped-${++scoped}');
          }(),
          _ => throw StateError('Unexpected request ${request.url}'),
        };
        return http.Response(jsonEncode(body), 200);
      });
      final repo = GuestRepoWriter(pdsUrl: origin, httpClient: mock);
      addTearDown(repo.close);
      final api = GuestIdentityApi(
        tokens: tokens,
        store: store,
        guests: host,
        publicBaseUrl: 'https://appview.example.com',
        handleDomain: 'example.com',
        throttle: IpThrottle(),
        cipher: cipher,
        tokenIssuer: GuestTokenIssuer(repo: repo, cipher: cipher),
      );
      final listener = SessionListener(
        store: store,
        throttle: IpThrottle(),
        ident: api,
      );
      await listener.start(port: 0, address: '127.0.0.1');
      addTearDown(listener.close);
      final base = Uri.parse('http://127.0.0.1:${listener.port}');
      final client = http.Client();
      addTearDown(client.close);
      Future<http.Response> exchange(
        String did, {
        bool guest = false,
      }) => client.post(
        base.resolve('/ident/hosted-publisher'),
        headers: {
          'authorization':
              'Bearer ${guest ? tokens.mintGuestSession(did) : store.issuePublisher(did)['session']}',
        },
      );

      expect((await exchange(_publisher, guest: true)).statusCode, 401);
      expect((await exchange('did:web:studio.example.com')).statusCode, 403);
      store.setModerationBlock(kind: 'did', target: _publisher);
      expect((await exchange(_publisher)).statusCode, 403);
      expect(host.created, 0);
      store.removeModerationBlock(kind: 'did', target: _publisher);

      // A pre-existing guest identity remains available to the player.
      const guest = 'did:plc:cccccccccccccccccccccccc';
      store.addRecoveryKey(
        StoredRecoveryKey(
          did: guest,
          pubkeyHash: 'guest',
          pubkeyJwk: {},
          guest: true,
          createdAt: DateTime.now().toUtc(),
        ),
      );
      store.upsertGuestCredential(
        StoredGuestCredential(
          did: guest,
          handle: 'anon.example.com',
          password: 'encrypted',
          createdAt: DateTime.now().toUtc(),
        ),
      );
      expect(
        store
            .linkIdentity(
              blueskyDid: _publisher,
              guestDid: guest,
              via: 'device_key',
            )
            .ok,
        isTrue,
      );

      final first = await exchange(_publisher);
      expect(first.statusCode, 200, reason: first.body);
      expect(first.headers['cache-control'], 'no-store');
      expect(jsonDecode(first.body), {
        'did': _storage,
        'pdsUrl': origin.toString(),
        'handle': startsWith('pub-'),
        'accessJwt': 'scoped-1-access',
      });
      final second = await exchange(_publisher);
      expect(second.statusCode, 200, reason: second.body);
      expect(jsonDecode(second.body)['accessJwt'], 'scoped-2-access');
      expect(host.created, 1);
      expect(
        store.identityLinkFor(_publisher, hostedPublisher: true)?.verifiedVia,
        'hosted_publisher',
      );
      expect(store.identityLinkFor(_publisher)?.guestDid, guest);
      expect(store.guestCredentialFor(_storage)?.password, startsWith('v1.'));
      expect(
        store.guestCredentialFor(_storage)?.refreshToken,
        startsWith('v1.'),
      );

      store.setModerationBlock(kind: 'did', target: _storage);
      expect((await exchange(_publisher)).statusCode, 403);
      final policy = await client.get(
        base.resolve('/v1/moderation?did=$_storage'),
      );
      expect(jsonDecode(policy.body), {
        'blocked': true,
        'browserReporting': true,
      });
    },
  );
}
