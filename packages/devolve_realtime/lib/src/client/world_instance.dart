import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'connection.dart';
import 'slot_mask.dart';
import 'world_module.dart';

/// A seated player inside a [WorldInstance].
final class WorldPeer {
  WorldPeer._(this.slot, this.id, this.key, this.identity);
  final int slot;
  final String id;
  final String key;
  final String? identity;
  GameConnection? transport;
  double? disconnectedAt;
  int packets = 0;
  int inboundBytes = 0;
  int window = -1;
  int bufferedAllowance = 0;
  int bufferedUntil = 0;
}

/// Backwards-compatible alias for [WorldPeer].
typedef HubPeer = WorldPeer;

/// A peer's connection transition, as reported to [WorldInstance.onPeerPresence].
enum PeerPresence {
  /// A new seat gained an open transport.
  joined,

  /// An existing seat (including a reconnect reservation) gained an open
  /// transport again.
  resumed,

  /// A seat lost its transport. The seat may survive through the resume
  /// grace as a reservation; it is no longer a connected peer.
  detached,
}

/// Zero-opinion realtime world kernel: manages compact slots (`1..64`),
/// identity-bound reconnect grace, fixed-step ticking, inbound/outbound rate
/// limits, and targeted raw WebSocket frame routing via [WorldSink].
class WorldInstance {
  WorldInstance(
    this.module, {
    this.simulationHz = 60,
    this.resumeGrace = const Duration(seconds: 15),
    String? worldKey,
    this.maxInboundMessagesPerSecond = defaultMaxPacketsPerSecond,
    this.maxInboundBytesPerSecond = 0,
    this.maxOutboundFanoutBytesPerSecond = 0,
    this.onOutboundBytes,
  }) : worldKey = worldKey ?? _randomToken() {
    if (module.capacity < 1 || module.capacity > 64) {
      throw RangeError.range(module.capacity, 1, 64, 'module.capacity');
    }
    module.attachSink(_InstanceSink(this));
  }

  final WorldModule module;
  final int simulationHz;
  final Duration resumeGrace;
  final String worldKey;

  /// Per-socket inbound message cap per 1-second window.
  final int maxInboundMessagesPerSecond;

  /// Per-socket inbound byte cap per 1-second window (`0` = disabled).
  final int maxInboundBytesPerSecond;

  /// Per-world outbound fan-out byte cap per 1-second window (`0` = disabled).
  final int maxOutboundFanoutBytesPerSecond;

  /// Optional observer invoked with each outbound fan-out byte count. Returning
  /// `false` drops the frame (used by daily Game egress circuit-breakers).
  bool Function(int bytes)? onOutboundBytes;

  /// Optional observer of peer connection transitions, for analytics. Called
  /// synchronously when a peer gains an open transport ([PeerPresence.joined]
  /// or [PeerPresence.resumed]) and when it loses one
  /// ([PeerPresence.detached]). A seat that survives the resume grace with no
  /// transport is a reservation, not a connected peer, and is reported as
  /// detached. Seats evicted by the grace timer were already detached.
  void Function(WorldPeer peer, PeerPresence presence)? onPeerPresence;

  static final _validSessionToken = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
  static const int maxInboundFrameBytes = 64 * 1024;
  static const int defaultMaxPacketsPerSecond = 120;

  final _peers = <String, WorldPeer>{};
  final _slotToPeer = <int, WorldPeer>{};
  final _transports = <GameConnection>{};
  final _watch = Stopwatch();
  Timer? _timer;
  int _nextId = 1;
  double _accum = 0;
  double _lastWatch = 0;
  int _outWindow = -1;
  int _outBytesInWindow = 0;
  bool _closed = false;

  int get peerCount => _peers.length;

  /// Every seated peer, connected or waiting out the resume grace. Read-only
  /// view for observers such as the runtime analytics sampler.
  Iterable<WorldPeer> get peers => _peers.values;

  bool hasPeer(String identity) => _peers.containsKey('id:$identity');
  int get connectedPeerCount => _peers.values
      .where((p) => p.transport != null && p.transport!.open)
      .length;
  int get tick => module.tick;
  bool get closed => _closed;

  static String _randomToken() {
    final rng = Random.secure();
    return List.generate(
      16,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// Starts the instance's own simulation timer. Omit when driven externally
  /// by a supervisor via [advance].
  void start() {
    if (_closed || _timer != null) return;
    _watch.start();
    _lastWatch = _watch.elapsedMicroseconds / 1e6;
    final period = Duration(microseconds: (1e6 / simulationHz).round());
    _timer = Timer.periodic(period, (_) {
      final now = _watch.elapsedMicroseconds / 1e6;
      final dt = (now - _lastWatch).clamp(0.0, 0.1);
      _lastWatch = now;
      advance(dt);
    });
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
  }

  /// Advances fixed-step simulation by [seconds] (clamped to 0.1 s) and reaps
  /// peers whose [resumeGrace] has expired.
  void advance(double seconds) {
    if (_closed) return;
    final clamped = seconds.clamp(0.0, 0.1);
    final dt = 1 / simulationHz;
    _accum += clamped;
    while (_accum >= dt) {
      _accum -= dt;
      module.update(dt);
    }
    _reap();
  }

  void _reap() {
    final graceSeconds = resumeGrace.inMilliseconds / 1000.0;
    final expired = <WorldPeer>[];
    for (final peer in _peers.values) {
      final at = peer.disconnectedAt;
      if (at != null && module.elapsed - at > graceSeconds) {
        expired.add(peer);
      }
    }
    for (final peer in expired) {
      _evictPeer(peer);
    }
  }

  int _allocateSlot() {
    for (var s = 1; s <= module.capacity; s++) {
      if (!_slotToPeer.containsKey(s)) return s;
    }
    return -1;
  }

  /// Accepts a connected transport, seats (or resumes) the peer in a compact
  /// slot `1..64`, and routes raw bytes to [module]. Sends zero automatic
  /// frames on connect.
  Future<WorldPeer?> runTransport(
    GameConnection transport, {
    void Function()? onDisconnected,
    String? identity,
    String? session,
  }) {
    if (_closed) {
      unawaited(transport.close(1001, 'Host closed the world'));
      onDisconnected?.call();
      return Future.value();
    }
    _watch.start();

    WorldPeer? existing;
    if (identity != null) {
      existing = _peers['id:$identity'];
    } else if (session != null && _validSessionToken.hasMatch(session)) {
      final candidate = _peers[session];
      if (candidate != null && candidate.identity == null) {
        existing = candidate;
      }
    }

    final WorldPeer peer;
    final resumed = existing != null;
    if (existing != null) {
      peer = existing;
      final prior = peer.transport;
      peer.transport = null;
      if (prior != null && !identical(prior, transport)) {
        unawaited(prior.close(1000, 'Reconnected elsewhere'));
      }
    } else {
      final slot = _allocateSlot();
      if (slot < 0) {
        unawaited(transport.close(1008, 'Session is full'));
        onDisconnected?.call();
        return Future.value();
      }
      final id = identity ?? 'p${_nextId++}';
      final key = identity != null
          ? 'id:$identity'
          : ((session != null &&
                    _validSessionToken.hasMatch(session) &&
                    !_peers.containsKey(session))
                ? session
                : _randomToken());
      peer = WorldPeer._(slot, id, key, identity);
      _peers[peer.key] = peer;
      _slotToPeer[slot] = peer;
    }

    peer.transport = transport;
    peer.disconnectedAt = null;
    _transports.add(transport);
    onPeerPresence?.call(
      peer,
      resumed ? PeerPresence.resumed : PeerPresence.joined,
    );

    StreamSubscription<Uint8List>? subscription;
    var detached = false;
    void detach() {
      if (detached) return;
      detached = true;
      _transports.remove(transport);
      unawaited(subscription?.cancel());
      if (identical(peer.transport, transport)) {
        peer.transport = null;
        if (transport.closeCode == 1000) {
          _evictPeer(peer);
        } else {
          peer.disconnectedAt = module.elapsed;
          module.onDisconnect(peer.slot);
        }
        onPeerPresence?.call(peer, PeerPresence.detached);
      }
      onDisconnected?.call();
    }

    subscription = transport.messages.listen(
      (raw) {
        if (_closed || !identical(peer.transport, transport)) return;
        final started = _watch.elapsedMicroseconds;
        try {
          if (raw.length > maxInboundFrameBytes) {
            unawaited(transport.close(1009, 'Message too large'));
            return;
          }
          if (!_allowPacket(peer, raw.length)) {
            unawaited(transport.close(1008, 'Input rate exceeded'));
            return;
          }
          module.onInput(peer.slot, raw);
        } finally {
          _allowBufferedBurst(started);
        }
      },
      onDone: detach,
      onError: (Object _) => detach(),
      cancelOnError: true,
    );

    if (resumed) {
      module.onReconnect(peer.slot);
    } else {
      module.onJoin(peer.slot, peer.id);
    }
    return Future.value(peer);
  }

  bool _allowPacket(WorldPeer peer, int byteCount) {
    final now = _watch.elapsedMilliseconds;
    final window = now ~/ 1000;
    if (peer.window != window) {
      peer.window = window;
      peer.packets = 0;
      peer.inboundBytes = 0;
    }
    if (++peer.packets > maxInboundMessagesPerSecond) {
      if (now <= peer.bufferedUntil && peer.bufferedAllowance > 0) {
        peer.bufferedAllowance--;
      } else {
        return false;
      }
    }
    if (maxInboundBytesPerSecond > 0) {
      peer.inboundBytes += byteCount;
      if (peer.inboundBytes > maxInboundBytesPerSecond) {
        return false;
      }
    }
    return true;
  }

  void _allowBufferedBurst(int startedMicros) {
    final stallMs = (_watch.elapsedMicroseconds - startedMicros) ~/ 1000;
    if (stallMs < 100) return;
    final untilMs = _watch.elapsedMilliseconds + 1000;
    final allowance = (stallMs * maxInboundMessagesPerSecond ~/ 1000).clamp(
      1,
      maxInboundMessagesPerSecond,
    );
    for (final peer in _peers.values) {
      peer.bufferedUntil = untilMs;
      peer.bufferedAllowance = allowance;
    }
  }

  void _evictPeer(WorldPeer peer) {
    if (_peers.remove(peer.key) == null) return;
    _slotToPeer.remove(peer.slot);
    module.onLeave(peer.slot);
  }

  void _send(Uint8List bytes, SlotMask targets) {
    if (_closed || targets.isEmpty) return;
    final recipients = <GameConnection>[];
    for (final peer in _peers.values) {
      if (!targets.contains(peer.slot)) continue;
      final t = peer.transport;
      if (t != null && t.open) recipients.add(t);
    }
    if (recipients.isEmpty) return;
    final fanoutBytes = bytes.length * recipients.length;
    if (maxOutboundFanoutBytesPerSecond > 0) {
      _watch.start();
      final window = _watch.elapsedMilliseconds ~/ 1000;
      if (_outWindow != window) {
        _outWindow = window;
        _outBytesInWindow = 0;
      }
      if (_outBytesInWindow + fanoutBytes > maxOutboundFanoutBytesPerSecond) {
        return;
      }
      _outBytesInWindow += fanoutBytes;
    }
    final observer = onOutboundBytes;
    if (observer != null && !observer(fanoutBytes)) {
      return;
    }
    for (final t in recipients) {
      t.send(bytes);
    }
  }

  void _kick(int slot, String reason) {
    final peer = _slotToPeer[slot];
    if (peer == null) return;
    final t = peer.transport;
    peer.transport = null;
    _evictPeer(peer);
    if (t != null) {
      onPeerPresence?.call(peer, PeerPresence.detached);
      unawaited(t.close(1008, reason));
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    stop();
    if (onPeerPresence != null) {
      for (final peer in _peers.values.toList()) {
        if (peer.transport != null) {
          onPeerPresence!(peer, PeerPresence.detached);
        }
      }
    }
    await Future.wait(
      _transports.toList().map(
        (transport) => transport.close(1001, 'Host closed the world'),
      ),
    );
    _transports.clear();
    _peers.clear();
    _slotToPeer.clear();
    module.dispose();
  }
}

final class _InstanceSink implements WorldSink {
  _InstanceSink(this._instance);
  final WorldInstance _instance;

  @override
  void send(Uint8List bytes, {SlotMask targets = SlotMask.all}) =>
      _instance._send(bytes, targets);

  @override
  void kick(int slot, [String reason = 'Removed by module']) =>
      _instance._kick(slot, reason);
}
