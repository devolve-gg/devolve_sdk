import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'connection.dart';
import 'endpoint_policy.dart';
import 'websocket.dart';

/// Concrete, zero-opinion WebSocket world client with automatic reconnect and
/// fresh play-ticket acquisition.
///
/// Delivers raw server payloads on [messages].
class WorldClient {
  WorldClient({
    required this.uri,
    this.connector,
    this.transportConnector,
    this.joinTimeout = const Duration(seconds: 15),
    this.reconnectWindow,
    this.ticketRefresher,
    Iterable<String> allowedRealtimeOrigins = const [],
  }) : _policy = RealtimeEndpointPolicy(allowedRealtimeOrigins);

  final RealtimeEndpointPolicy _policy;

  final Uri uri;
  final Future<GameConnection> Function()? connector;
  final Future<GameConnection> Function(Uri)? transportConnector;
  final Duration joinTimeout;
  final Duration? reconnectWindow;

  /// Fresh-ticket acquisition for managed-node reconnects (since the initial
  /// one-time `?ticket=` is consumed by the first WebSocket upgrade).
  final Future<Uri> Function()? ticketRefresher;

  static const maxPreListenerFrames = 32;
  final _preListenerFrames = Queue<Uint8List>();
  late final _messagesController = StreamController<Uint8List>.broadcast(
    onListen: _flushPreListenerFrames,
  );
  final String _clientSession = _randomSession();

  Stream<Uint8List> get messages => _messagesController.stream;

  void Function()? onChanged;
  void Function(Map<String, dynamic>)? onEvent;

  GameConnection? _socket;
  String? error;
  bool closed = false;
  bool connected = false;
  bool reconnecting = false;
  bool _connecting = false;
  bool _hasConnectedOnce = false;
  Future<void>? _closing;
  Timer? _retry;
  int _attempt = 0;
  int get reconnectAttempt => _attempt;
  Stopwatch? _resumeWatch;

  static String _randomSession() {
    final rng = Random.secure();
    return List.generate(
      12,
      (_) => rng.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  /// Opens the underlying WebSocket transport and resolves as soon as the
  /// connection is open.
  Future<void> connect() async {
    if (connected || _connecting || closed) return;
    _connecting = true;
    GameConnection? opening;
    var abandoned = false;

    try {
      var target = uri;
      if (connector == null ||
          transportConnector != null ||
          ticketRefresher != null) {
        _checkDestination(uri);
        if ((_hasConnectedOnce || _attempt > 0) && ticketRefresher != null) {
          target = await ticketRefresher!();
          _checkDestination(target);
          if (RealtimeEndpointPolicy.originOf(target) !=
                  RealtimeEndpointPolicy.originOf(uri) ||
              target.path != uri.path) {
            throw ArgumentError('A reconnect must target the original world');
          }
        }
      }
      if (closed) return;
      // An anonymous client's generated resume secret only goes to its original world.
      final connectTarget = target.replace(
        queryParameters: {
          ...target.queryParameters,
          if (!target.queryParameters.containsKey('session'))
            'session': _clientSession,
        },
      );
      final socket =
          await (transportConnector?.call(connectTarget) ??
                  connector?.call() ??
                  WebSocketGameConnection.connect(connectTarget))
              .then((connection) async {
                if (abandoned || closed) {
                  await connection.close(1000, 'Connection cancelled');
                  throw StateError('Connection cancelled');
                }
                return opening = connection;
              })
              .timeout(joinTimeout);
      if (closed) {
        await socket.close(1000, 'Client closed');
        return;
      }
      _socket = socket;
      final wasReconnecting = reconnecting;
      connected = true;
      reconnecting = false;
      _hasConnectedOnce = true;
      _attempt = 0;
      _resumeWatch = null;
      error = null;

      socket.messages.listen(
        (bytes) {
          if (_socket != socket || closed) return;
          if (_messagesController.hasListener) {
            _messagesController.add(bytes);
          } else {
            if (_preListenerFrames.length == maxPreListenerFrames) {
              _preListenerFrames.removeFirst();
            }
            _preListenerFrames.addLast(bytes);
          }
        },
        onDone: () => _handleDisconnect(socket),
        onError: (Object _) => _handleDisconnect(socket),
        cancelOnError: true,
      );

      if (wasReconnecting) {
        onEvent?.call({'kind': 'reconnected'});
      }
      onChanged?.call();
    } catch (e) {
      abandoned = true;
      if (_socket == opening) _socket = null;
      await opening?.close();
      connected = false;
      if (_hasConnectedOnce && !closed && error == null) {
        _scheduleReconnect();
      }
      rethrow;
    } finally {
      _connecting = false;
    }
  }

  void _checkDestination(Uri target) {
    if (target.scheme != 'ws' && target.scheme != 'wss') {
      throw ArgumentError('Expected a WebSocket world URL');
    }
    RealtimeEndpointPolicy.originOf(target);
    if (_policy.origins.isNotEmpty ||
        ticketRefresher != null ||
        target.hasQuery) {
      _policy.requireTrusted(target);
    }
  }

  void _handleDisconnect(GameConnection socket) {
    if (_socket != socket) return;
    _socket = null;
    connected = false;
    final code = socket.closeCode;
    final reason = socket.closeReason;
    if (closed || code == 1000 || code == 1008 || code == 1009) {
      final wasClosed = closed;
      closed = true;
      reconnecting = false;
      _retry?.cancel();
      if (code == 1008 || code == 1009) {
        error = (reason != null && reason.isNotEmpty)
            ? reason
            : 'Connection closed ($code)';
        onEvent?.call({
          'kind': 'closed',
          'reason': code == 1008 ? 'evicted' : 'error',
          'message': error,
        });
      } else if (!wasClosed) {
        onEvent?.call({
          'kind': 'closed',
          'reason': 'leave',
          if (reason != null && reason.isNotEmpty) 'message': reason,
        });
      }
      onChanged?.call();
      return;
    }
    _scheduleReconnect();
    onChanged?.call();
  }

  void _scheduleReconnect() {
    if (closed || _retry?.isActive == true) return;
    final window = reconnectWindow;
    _resumeWatch ??= Stopwatch()..start();
    if (window != null && _resumeWatch!.elapsed >= window) {
      reconnecting = false;
      error = 'Reconnect window expired';
      onEvent?.call({'kind': 'closed', 'reason': 'error', 'message': error});
      onChanged?.call();
      return;
    }
    reconnecting = true;
    _attempt++;
    onEvent?.call({'kind': 'reconnecting', 'attempt': _attempt});
    final delayMs = (250 * (1 << (_attempt - 1).clamp(0, 5))).clamp(250, 4000);
    _retry = Timer(Duration(milliseconds: delayMs), () {
      if (closed) return;
      unawaited(connect().catchError((Object _) {}));
    });
  }

  void _flushPreListenerFrames() {
    while (_preListenerFrames.isNotEmpty) {
      _messagesController.add(_preListenerFrames.removeFirst());
    }
  }

  void sendBytes(Uint8List bytes) {
    if (connected) _socket?.send(bytes);
  }

  // Browser callers can send 1000 or application codes in 3000..4999.
  // The hub treats 1000 as a permanent leave and releases the player's slot.
  static const _interrupted = 4001;

  /// Drops the current socket without closing the client, triggering
  /// automatic reconnect (used in tests).
  void dropConnection() {
    final s = _socket;
    if (s != null) {
      unawaited(s.close(_interrupted, 'Simulated drop'));
    }
  }

  Future<void> interruptConnection() async {
    connected = false;
    await _socket?.close(_interrupted, 'Interrupted');
  }

  /// Cleanly closes the connection with RFC 6455 `1000` so the server releases
  /// the slot immediately without waiting for `resumeGrace`.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    closed = true;
    connected = false;
    reconnecting = false;
    _retry?.cancel();
    final socket = _socket;
    _socket = null;
    _preListenerFrames.clear();
    try {
      await socket?.close(1000, 'Client left');
    } finally {
      await _messagesController.close();
    }
  }
}
