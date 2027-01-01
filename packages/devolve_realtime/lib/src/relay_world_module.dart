import 'dart:convert';
import 'dart:typed_data';

import 'client/slot_mask.dart';
import 'client/world_module.dart';

final class _RelayPeer {
  _RelayPeer(this.did, this.joinOrder);
  final String did;
  final int joinOrder;
  bool userMessages = false;
}

/// Level 1 built-in stateless stock relay implemented natively as a [WorldModule].
///
/// Stores zero game state, grants zero join-order privileges on the server,
/// tracks connected participant DIDs strictly in join order, and stamps every
/// broadcast or direct message with the sender's verified DID:
/// - `0xff` empty frame: opt-in to authenticated messages; echoes caller's DID.
/// - `0xff <payload>` (`1..1,023` bytes): broadcasts
///   `[0xff, didLenHi, didLenLo, ...senderDidUtf8, ...payload]` to all other
///   opted-in slots.
/// - `0xfe <targetDidLenHi> <targetDidLenLo> <targetDidUtf8> <payload>`
///   (`1..1,023` payload bytes): delivers
///   `[0xfe, didLenHi, didLenLo, ...senderDidUtf8, ...payload]` strictly to
///   opted-in slots belonging to `targetDid` (excluding the sending slot).
/// - `0x00 <payload>` (`≤ 1,023` bytes): legacy slot-prefixed broadcast
///   `[slot, ...payload]` to all other slots.
/// - Presence roster: broadcasts `{"participants":["did:...", ...]}` ordered by
///   join time whenever peers join, reconnect, or leave.
class RelayWorldModule implements WorldModule {
  RelayWorldModule({this.capacity = 16}) {
    if (capacity < 1 || capacity > 64) {
      throw RangeError.range(capacity, 1, 64, 'capacity');
    }
  }

  static const int userMessageMarker = 0xff;
  static const int directMessageMarker = 0xfe;
  static const int maxBinaryPayloadBytes = 1023;
  static const int maxDidBytes = 512;

  @override
  final int capacity;

  @override
  int tick = 0;

  @override
  double elapsed = 0;

  int _nextJoinOrder = 0;
  final Map<int, _RelayPeer> _slots = <int, _RelayPeer>{};
  WorldSink? _sink;

  @override
  void attachSink(WorldSink sink) {
    _sink = sink;
  }

  @override
  void onJoin(int slot, String peerId) {
    if (slot < 1 || slot > 64) return;
    _slots[slot] = _RelayPeer(peerId, ++_nextJoinOrder);
    _broadcastRoster(SlotMask.all);
  }

  @override
  void onReconnect(int slot) {
    final peer = _slots[slot];
    if (peer == null) return;
    peer.userMessages = false;
    _broadcastRoster(SlotMask.ofSlot(slot));
  }

  @override
  void onDisconnect(int slot) {
    // Keep the peer's slot and join order during the reconnect grace window.
  }

  @override
  void onLeave(int slot) {
    if (_slots.remove(slot) != null) {
      _broadcastRoster(SlotMask.all);
    }
  }

  @override
  void onInput(int slot, Uint8List bytes) {
    if (bytes.isEmpty) return;
    final first = bytes[0];
    if (first == userMessageMarker) {
      _handleUserMessage(slot, Uint8List.sublistView(bytes, 1));
      return;
    }
    if (first == directMessageMarker) {
      _handleDirectMessage(slot, Uint8List.sublistView(bytes, 1));
      return;
    }
    if (first == 0) {
      _handleLegacyBinary(slot, Uint8List.sublistView(bytes, 1));
    }
  }

  void _handleUserMessage(int slot, Uint8List data) {
    final sender = _slots[slot];
    if (sender == null ||
        !sender.did.startsWith('did:') ||
        data.length > maxBinaryPayloadBytes) {
      return;
    }
    if (data.isEmpty) {
      sender.userMessages = true;
    } else if (!sender.userMessages) {
      return;
    }
    final packet = _stampSender(userMessageMarker, sender.did, data);
    if (packet == null) return;

    if (data.isEmpty) {
      _sink?.send(packet, targets: SlotMask.ofSlot(slot));
      return;
    }
    var targets = SlotMask.none;
    for (final entry in _slots.entries) {
      if (entry.key != slot && entry.value.userMessages) {
        targets = targets | SlotMask.ofSlot(entry.key);
      }
    }
    if (targets.isNotEmpty) {
      _sink?.send(packet, targets: targets);
    }
  }

  void _handleDirectMessage(int slot, Uint8List data) {
    final sender = _slots[slot];
    if (sender == null ||
        !sender.did.startsWith('did:') ||
        !sender.userMessages ||
        data.length < 3) {
      return;
    }
    final targetLen = (data[0] << 8) | data[1];
    if (targetLen <= 0 ||
        targetLen > maxDidBytes ||
        2 + targetLen >= data.length) {
      return;
    }
    final payload = Uint8List.sublistView(data, 2 + targetLen);
    if (payload.isEmpty || payload.length > maxBinaryPayloadBytes) {
      return;
    }
    final String targetDid;
    try {
      targetDid = utf8.decode(Uint8List.sublistView(data, 2, 2 + targetLen));
    } on FormatException {
      return;
    }
    if (!targetDid.startsWith('did:')) return;

    var targets = SlotMask.none;
    for (final entry in _slots.entries) {
      if (entry.key != slot &&
          entry.value.userMessages &&
          entry.value.did == targetDid) {
        targets = targets | SlotMask.ofSlot(entry.key);
      }
    }
    if (targets.isEmpty) return;

    final packet = _stampSender(directMessageMarker, sender.did, payload);
    if (packet != null) {
      _sink?.send(packet, targets: targets);
    }
  }

  static Uint8List? _stampSender(int marker, String senderDid, Uint8List data) {
    final didBytes = utf8.encode(senderDid);
    if (didBytes.length > 0xffff) return null;
    return Uint8List(3 + didBytes.length + data.length)
      ..[0] = marker
      ..[1] = (didBytes.length >> 8) & 0xff
      ..[2] = didBytes.length & 0xff
      ..setRange(3, 3 + didBytes.length, didBytes)
      ..setRange(3 + didBytes.length, 3 + didBytes.length + data.length, data);
  }

  void _handleLegacyBinary(int slot, Uint8List data) {
    if (slot < 1 || slot > 64 || data.length > maxBinaryPayloadBytes) return;
    final packet = Uint8List(1 + data.length)
      ..[0] = slot
      ..setRange(1, 1 + data.length, data);
    _sink?.send(packet, targets: SlotMask.all & ~SlotMask.ofSlot(slot));
  }

  Uint8List _encodeRoster() {
    final peers = _slots.values.toList()
      ..sort((a, b) => a.joinOrder.compareTo(b.joinOrder));
    final seen = <String>{};
    final participants = <String>[
      for (final peer in peers)
        if (seen.add(peer.did)) peer.did,
    ];
    return Uint8List.fromList(
      utf8.encode(jsonEncode({'participants': participants})),
    );
  }

  void _broadcastRoster(SlotMask targets) {
    final sink = _sink;
    if (sink == null || targets.isEmpty) return;
    sink.send(_encodeRoster(), targets: targets);
  }

  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  void dispose() {
    _slots.clear();
    _sink = null;
  }
}
