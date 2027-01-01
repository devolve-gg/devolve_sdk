import 'dart:async';
import 'dart:convert';

import 'package:devolve_core/devolve_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

const game =
    'at://did:plc:cccccccccccccccccccccccc/gg.devolve.game.catalog/3k2a222222223';
const guestDid = 'did:plc:dddddddddddddddddddddddd';

void main() {
  late Devolve sdk;
  late MemoryGuestAccountStore store;
  late Completer<void> recovering, resume;
  late Completer<PlayerSession> login;
  late List<String> revoked;
  late bool offline;
  late http.Client client;

  PlayerSession alice() => PlayerSession.authorized(
    did: 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa',
    handle: 'alice.example.com',
    pdsUrl: Uri.https('alice.pds.example'),
    client: client,
    appViewSession: 'gs_alice',
  );

  setUp(() {
    store = MemoryGuestAccountStore();
    recovering = Completer<void>();
    resume = Completer<void>();
    login = Completer<PlayerSession>();
    revoked = [];
    offline = false;
    client = MockClient((request) async {
      switch (request.url.path) {
        case '/ident/logout':
          expect(request.method, 'POST');
          expect(request.followRedirects, isFalse);
          revoked.add(request.headers['authorization']!);
          return http.Response('{"ok":true}', offline ? 503 : 200);
        case '/ident/nonce':
          return http.Response('{"nonce":"test"}', 200);
        case '/ident/recover':
          recovering.complete();
          await resume.future;
        case '/ident/device-account':
          break;
        default:
          fail('Unexpected route ${request.url.path}');
      }
      return http.Response(
        jsonEncode({
          'did': guestDid,
          'session': request.url.path.endsWith('recover')
              ? 'gs_renewed'
              : 'gs_guest',
        }),
        200,
      );
    });
    sdk = Devolve(
      game: game,
      appView: Uri.https('api.example.com'),
      realtimeOrigin: Uri.https('play.example.com'),
      playUrl: Uri.https('play.example.com', '/g/chess'),
      httpClient: client,
      publicClient: client,
      accountStore: store,
      onSignIn: ({required String handle}) => login.future,
    );
  });

  test('late sign-in is discarded and revoked after logout', () async {
    final pending = sdk.signIn(handle: 'alice.example.com');
    await sdk.signOut();
    login.complete(alice());
    await expectLater(pending, throwsStateError);
    expect(await sdk.currentUser(), isNull);
    expect(revoked, ['Bearer gs_alice']);
  });

  test('logout during recovery cannot restore a deleted device key', () async {
    final guest = await sdk.signInAsGuest();
    await sdk.signOut();
    expect((await store.load())!.session, isNull);
    expect(() => guest.getRecord('com.example.game', 'a'), throwsStateError);
    final pending = sdk.currentUser();
    await recovering.future;
    await sdk.signOut(clearGuest: true);
    expect(await store.load(), isNull);
    resume.complete();
    expect(await pending, isNull);
    expect(await store.load(), isNull);
    expect(await sdk.currentUser(), isNull);
    expect(revoked, ['Bearer gs_guest', 'Bearer gs_renewed']);
  });

  test('guest restore cannot overwrite a newer login', () async {
    await sdk.signInAsGuest();
    await sdk.signOut();
    final pending = sdk.currentUser();
    await recovering.future;
    login.complete(alice());
    final active = await sdk.signIn(handle: 'alice.example.com');
    resume.complete();
    expect(await pending, same(active));
    expect(await sdk.currentUser(), same(active));
    expect((await store.load())!.session, isNull);
  });

  test('an attached session supersedes an unfinished OAuth callback', () async {
    final pending = sdk.signIn(handle: 'alice.example.com');
    final active = sdk.attachSession(alice());
    login.complete(alice());
    await expectLater(pending, throwsStateError);
    expect(await sdk.currentUser(), same(active));
    expect(revoked, isEmpty);
  });

  test('logout during linking never activates the new identity', () async {
    final guest = await sdk.signInAsGuest();
    final link = guest.linkAccount(handle: 'alice.example.com');
    await sdk.signOut(clearGuest: true);
    login.complete(alice());
    await expectLater(link, throwsStateError);
    expect(await sdk.currentUser(), isNull);
    expect(revoked, ['Bearer gs_guest', 'Bearer gs_alice']);
  });

  test(
    'remote failure is reported after clearing both local accounts',
    () async {
      await sdk.signInAsGuest();
      sdk.attachSession(alice());
      offline = true;
      await expectLater(
        sdk.signOut(clearGuest: true),
        throwsA(isA<GuestIdentityException>()),
      );
      expect(await sdk.currentUser(), isNull);
      expect(await store.load(), isNull);
      expect(revoked, unorderedEquals(['Bearer gs_alice', 'Bearer gs_guest']));
    },
  );
}
