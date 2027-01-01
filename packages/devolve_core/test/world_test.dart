import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart';
import 'package:devolve_realtime/devolve_realtime.dart';
import 'package:test/test.dart';

class EchoCounterAuthority implements WorldModule {
  EchoCounterAuthority({this.capacity = 2, this.initial});

  @override
  final int capacity;
  final Uint8List? initial;
  @override
  int tick = 0;
  @override
  double elapsed = 0;

  late WorldSink _sink;
  final Map<int, String> peers = {};
  final Map<int, int> counts = {};
  final List<String> events = [];

  @override
  void attachSink(WorldSink sink) => _sink = sink;

  @override
  void onJoin(int slot, String peerId) {
    peers[slot] = peerId;
    counts[slot] = 0;
    events.add('join:$slot:$peerId');
    final first = initial;
    if (first != null) _sink.send(first, targets: SlotMask.ofSlot(slot));
  }

  @override
  void onReconnect(int slot) {
    events.add('reconnect:$slot');
    _sink.send(
      utf8.encode(
        jsonEncode({'reconnected': slot, 'count': counts[slot] ?? 0}),
      ),
      targets: SlotMask.ofSlot(slot),
    );
  }

  @override
  void onDisconnect(int slot) => events.add('disconnect:$slot');

  @override
  void onLeave(int slot) {
    events.add('leave:$slot');
    peers.remove(slot);
    counts.remove(slot);
  }

  @override
  void onInput(int slot, Uint8List bytes) {
    final text = utf8.decode(bytes, allowMalformed: true);
    if (text == 'inc') {
      counts[slot] = (counts[slot] ?? 0) + 1;
      _sink.send(
        utf8.encode(jsonEncode({'slot': slot, 'count': counts[slot]})),
      );
    } else if (text == 'unicast') {
      _sink.send(utf8.encode('only:$slot'), targets: SlotMask.ofSlot(slot));
    } else if (text.startsWith('kick:')) {
      final target = int.parse(text.substring(5));
      _sink.kick(target, 'Kicked');
    } else {
      final out = Uint8List(1 + bytes.length);
      out[0] = slot;
      out.setRange(1, out.length, bytes);
      _sink.send(out);
    }
  }

  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {}
}

Future<void> until(bool Function() done) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('Timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  test(
    'SlotMask handles all 64 slots safely across lo and hi 32-bit words',
    () {
      expect(SlotMask.none.isEmpty, isTrue);
      expect(SlotMask.all.contains(1), isTrue);
      expect(SlotMask.all.contains(32), isTrue);
      expect(SlotMask.all.contains(33), isTrue);
      expect(SlotMask.all.contains(64), isTrue);

      final s1 = SlotMask.ofSlot(1);
      final s33 = SlotMask.ofSlot(33);
      final s64 = SlotMask.ofSlot(64);
      final combined = s1 | s33 | s64;
      expect(combined.contains(1), isTrue);
      expect(combined.contains(2), isFalse);
      expect(combined.contains(33), isTrue);
      expect(combined.contains(64), isTrue);
    },
  );

  test(
    'WorldInstance sends zero frames on connect, routes bytes, unicast, and kick',
    () async {
      final authority = EchoCounterAuthority(capacity: 2);
      final host = WorldServer(authority, simulationHz: 60);
      await host.start(port: 0, address: InternetAddress.loopbackIPv4);
      addTearDown(host.close);

      final first = WorldClient(uri: host.localUri);
      final second = WorldClient(uri: host.localUri);
      addTearDown(first.close);
      addTearDown(second.close);

      final firstText = <String>[];
      final secondText = <String>[];
      final secondBytes = <Uint8List>[];
      first.messages.listen(
        (bytes) => firstText.add(utf8.decode(bytes, allowMalformed: true)),
      );
      second.messages.listen((bytes) {
        if (bytes.isNotEmpty && bytes[0] == 1) {
          secondBytes.add(bytes);
        } else {
          secondText.add(utf8.decode(bytes));
        }
      });

      await first.connect();
      await second.connect();

      // Zero automatic frames sent on connect.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(firstText, isEmpty);
      expect(secondText, isEmpty);

      // Broadcast a UTF-8 payload.
      first.sendBytes(utf8.encode('inc'));
      await until(() => secondText.isNotEmpty);
      expect(jsonDecode(secondText.last), {'slot': 1, 'count': 1});

      // Unicast via SlotMask.ofSlot.
      first.sendBytes(utf8.encode('unicast'));
      await until(() => firstText.contains('only:1'));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(secondText.contains('only:1'), isFalse);

      // Raw binary frame at offset 0 (no 0x44 / 0x49 header bytes).
      first.sendBytes(Uint8List.fromList([0xAA, 0xBB, 0xCC]));
      await until(() => secondBytes.isNotEmpty);
      expect(secondBytes.last, Uint8List.fromList([1, 0xAA, 0xBB, 0xCC]));

      // Abrupt drop triggers reconnect + onReconnect(slot) preserving slot & count.
      await first.interruptConnection();
      await until(() => firstText.any((m) => m.contains('"reconnected":1')));
      expect(jsonDecode(firstText.last), {'reconnected': 1, 'count': 1});

      // Authority kick closes target with 1008 and does not reconnect.
      first.sendBytes(utf8.encode('kick:2'));
      await until(() => !second.connected && second.error != null);
      expect(second.reconnecting, isFalse);
      expect(authority.peers.containsKey(2), isFalse);

      // Clean close (1000) releases slot immediately.
      await first.close();
      await until(() => authority.peers.isEmpty);
    },
  );

  test(
    'closing a hub closes connected peers and rejects new attaches',
    () async {
      final authority = EchoCounterAuthority(capacity: 2);
      final hub = WorldInstance(authority);
      final pair = MemoryTransportPair();
      final seated = await hub.runTransport(pair.b);
      expect(seated, isNotNull);
      await hub.close();
      expect(pair.a.open, isFalse);
      final latePair = MemoryTransportPair();
      expect(await hub.runTransport(latePair.b), isNull);
      expect(latePair.a.open, isFalse);
    },
  );

  test(
    'a frame sent during join reaches a listener attached after join',
    () async {
      final initial = Uint8List.fromList([0, 255, 42]);
      final server = WorldServer(EchoCounterAuthority(initial: initial));
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      addTearDown(server.close);
      final client = await Devolve.node(
        server.localUri.replace(scheme: 'http').origin,
      ).worlds.join(WorldInvite(url: server.localUri));
      addTearDown(client.close);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(
        await client.messages.first.timeout(const Duration(seconds: 2)),
        initial,
      );
    },
  );

  test('the pre-listener queue retains the newest frames in order', () async {
    final pair = MemoryTransportPair();
    final client = WorldClient(
      uri: Uri.parse('memory://world'),
      connector: () async => pair.a,
    );
    addTearDown(client.close);
    const limit = WorldClient.maxPreListenerFrames;
    await client.connect();
    for (var i = 0; i < limit + 2; i++) {
      final bytes = Uint8List.fromList([i]);
      pair.b.send(bytes);
      bytes[0] = 255;
    }
    await Future<void>.delayed(Duration.zero);

    expect(
      await client.messages
          .take(limit)
          .map((bytes) => bytes.single)
          .toList()
          .timeout(const Duration(seconds: 2)),
      List.generate(limit, (i) => i + 2),
    );
  });
}
