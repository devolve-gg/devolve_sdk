import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

class _StateAuthority implements WorldModule {
  @override
  final int capacity = 8;
  @override
  int tick = 0;
  @override
  double elapsed = 0;

  late WorldSink _sink;
  final Map<int, String> slotDid = {};
  final Map<String, int> scoreByDid = {};

  @override
  void attachSink(WorldSink sink) => _sink = sink;

  @override
  void onJoin(int slot, String peerId) {
    slotDid[slot] = peerId;
  }

  @override
  void onReconnect(int slot) {
    final did = slotDid[slot];
    if (did != null) {
      _sink.send(
        utf8.encode(jsonEncode({'did': did, 'score': scoreByDid[did] ?? 0})),
        targets: SlotMask.ofSlot(slot),
      );
    }
  }

  @override
  void onDisconnect(int slot) {}

  @override
  void onLeave(int slot) {
    final did = slotDid.remove(slot);
    if (did != null) scoreByDid.remove(did);
  }

  @override
  void onInput(int slot, Uint8List bytes) {
    final text = utf8.decode(bytes);
    final msg = jsonDecode(text) as Map<String, dynamic>;
    final did = slotDid[slot]!;
    scoreByDid[did] = msg['score'] as int;
    _sink.send(utf8.encode(jsonEncode({'did': did, 'score': scoreByDid[did]})));
  }

  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {}
}

Future<void> main() async {
  test(
    'reconnect acquires a fresh one-time ticket and preserves player state',
    () async {
      const hostDid = 'did:plc:reconnecthost';
      const playerDid = 'did:plc:sam0000000000000';
      const tid = '3k2a222222222';
      final realtime = RealtimeServer(
        requirePlayTicket: false,
        authenticatePlayer: (_) => playerDid,
        worldBuilder: (worldKey, config) => (
          instance: WorldInstance(_StateAuthority(), worldKey: worldKey),
          destroyOnIdle: true,
          onDispose: null,
        ),
        fetchWorldRecord: (did, rkey) async => did == hostDid && rkey == tid
            ? {
                'game': 'at://$hostDid/gg.devolve.game.catalog/$tid',
                'capacity': 8,
                'expiresAt': DateTime.now()
                    .toUtc()
                    .add(const Duration(hours: 1))
                    .toIso8601String(),
              }
            : null,
      );
      addTearDown(realtime.close);

      final consumed = <String>{};
      var nextTicket = 0;
      final httpServer = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => httpServer.close(force: true));
      httpServer.listen((request) async {
        final token = request.uri.queryParameters['token'];
        if (token == null || !consumed.add(token)) {
          request.response.statusCode = HttpStatus.unauthorized;
          await request.response.close();
          return;
        }
        if (!await realtime.handle(request)) {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
        }
      });

      var refreshes = 0;
      Uri playUri() => Uri.parse(
        'ws://127.0.0.1:${httpServer.port}/play/$hostDid/$tid'
        '?token=tok_${nextTicket++}',
      );
      final client = WorldClient(
        uri: playUri(),
        allowedRealtimeOrigins: ['http://127.0.0.1:${httpServer.port}'],
        ticketRefresher: () async {
          refreshes++;
          return playUri();
        },
      );
      addTearDown(client.close);

      final received = <Map<String, dynamic>>[];
      client.messages
          .map(utf8.decode)
          .listen(
            (raw) => received.add(jsonDecode(raw) as Map<String, dynamic>),
          );

      await client.connect();
      expect(client.connected, isTrue);
      client.sendBytes(utf8.encode(jsonEncode({'score': 42})));

      final publishDeadline = DateTime.now().add(const Duration(seconds: 5));
      while (!received.any((m) => m['score'] == 42)) {
        if (DateTime.now().isAfter(publishDeadline)) {
          fail('published player state never echoed before drop');
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }

      received.clear();
      client.dropConnection();

      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!(client.connected &&
          refreshes >= 1 &&
          received.any((m) => m['did'] == playerDid && m['score'] == 42))) {
        if (DateTime.now().isAfter(deadline)) {
          fail(
            'reconnect did not restore $playerDid '
            '(connected=${client.connected}, refreshes=$refreshes)',
          );
        }
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(refreshes, greaterThanOrEqualTo(1));
    },
  );
}
