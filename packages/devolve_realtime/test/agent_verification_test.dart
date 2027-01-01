import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:devolve_realtime/client.dart';
import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

Future<HttpServer> serve(AgentRelay relay) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen(relay.handle);
  addTearDown(() async {
    await relay.close();
    await server.close(force: true);
  });
  return server;
}

void main() {
  test(
    'proof binds a player to the live tab and ends with its lease',
    () async {
      var now = DateTime.utc(2026);
      final relay = AgentRelay(clock: () => now);
      final server = await serve(relay);
      final origin = 'http://127.0.0.1:${server.port}';
      final registered = Completer<void>();
      final channel = AgentChannel(
        serverName: 'test',
        tools: [],
        allowedRelayOrigins: [origin],
        onStatus: (status) {
          if (status == 'Listening for your agent.' && !registered.isCompleted) {
            registered.complete();
          }
        },
      );
      addTearDown(channel.stop);
      final pairing = channel.start(Uri.parse(origin));
      await registered.future;
      PairingChallenge issue(String session) => relay.challengePlayer(
        pairingId: pairing.id,
        playerSessionId: session,
      )!;
      final expired = issue('player');
      now = now.add(const Duration(seconds: 31));
      channel.provePlayerSession(expired.nonce);
      expect(await expired.verified, isNull);

      final other = issue('other-player');
      final challenge = issue('player');
      channel.provePlayerSession(challenge.nonce);
      final proof = (await challenge.verified)!;
      expect(await other.verified, isNull);
      expect(proof.pairingId, pairing.id);
      expect(proof.playerSessionId, 'player');
      expect(proof.isLive, isTrue);
      expect(
        relay.challengePlayer(
          pairingId: pairing.id,
          playerSessionId: 'other-player',
        ),
        isNull,
      );
      now = now.add(const Duration(minutes: 30));
      expect(proof.isLive, isFalse);
      expect(
        relay.challengePlayer(pairingId: pairing.id, playerSessionId: 'player'),
        isNull,
      );
      await proof.disconnected;
    },
  );

  test(
    'socket replacement and disconnect revoke pending and verified sessions',
    () async {
      final relay = AgentRelay();
      final server = await serve(relay);
      final tabKey = 'a' * 64;
      String digest(String value) =>
          sha256.convert(utf8.encode(value)).toString();
      final id = digest(digest(tabKey));
      PairingChallenge? issue() =>
          relay.challengePlayer(pairingId: id, playerSessionId: 'player');
      expect(issue(), isNull);

      Future<WebSocket> dial({required bool start}) async {
        final socket = await WebSocket.connect(
          'ws://127.0.0.1:${server.port}/agent/backhaul/$id?start=${start ? 1 : 0}',
          protocols: [AgentRelay.protocol, tabKey],
        );
        final registered = Completer<void>();
        socket.listen((raw) {
          if (jsonDecode(raw as String)['type'] == 'registered' &&
              !registered.isCompleted) {
            registered.complete();
          }
        });
        socket.add(
          jsonEncode({'type': 'register', 'serverName': 'test', 'tools': []}),
        );
        await registered.future;
        return socket;
      }

      void prove(WebSocket socket, PairingChallenge c) =>
          socket.add(jsonEncode({'type': 'prove-player', 'nonce': c.nonce}));

      final first = await dial(start: true);
      final pending = issue()!;
      final second = await dial(start: false);
      expect(await pending.verified, isNull);
      final fresh = issue()!;
      prove(second, pending);
      prove(second, fresh);
      final before = (await fresh.verified)!;
      expect(before.isLive, isTrue);
      final third = await dial(start: false);
      await before.disconnected;
      expect(before.isLive, isFalse);
      final newChallenge = issue()!;
      prove(third, fresh);
      prove(third, newChallenge);
      final after = (await newChallenge.verified)!;
      expect(after.connectionId, isNot(before.connectionId));
      await third.close(4000, 'interrupted');
      await after.disconnected;
      expect(after.isLive, isFalse);
      expect(issue(), isNull);
      final fourth = await dial(start: false);
      final shutdown = issue()!;
      await relay.close();
      expect(await shutdown.verified, isNull);
      await Future.wait([first.done, second.done, fourth.done]);
    },
  );
}
