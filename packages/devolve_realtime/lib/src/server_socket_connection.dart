import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../engine.dart';

/// Server-side WebSocket adapter for [WorldInstance]. Enforces RFC 6455 ping
/// keepalive (`5 s`), inbound frame size cap (`64 KiB`), per-second message
/// and byte rate limits (`60 msg/s`, `16 KiB/s`), and outbound slow-consumer
/// protection (closing with `1001` if writes fail or exceed the outbound cap).
final class ServerWebSocketConnection implements GameConnection {
  ServerWebSocketConnection(
    this._socket, {
    this.maxMessageBytes = 64 * 1024,
    this.maxMessagesPerSecond = 60,
    this.maxBytesPerSecond = defaultMaxBytesPerSecond,
    this.maxOutboundBytesPerSecond = 2 * 1024 * 1024,
  }) {
    _socket.pingInterval = const Duration(seconds: 5);
    _socket.done.catchError((Object _) {});
  }

  static const defaultMaxBytesPerSecond = 16 * 1024;

  final WebSocket _socket;
  final int maxMessageBytes;
  final int maxMessagesPerSecond;
  final int maxBytesPerSecond;
  final int maxOutboundBytesPerSecond;

  final _frames = StreamController<Uint8List>();
  StreamSubscription<dynamic>? _incoming;
  int _windowSecond = 0;
  int _windowCount = 0;
  int _windowBytes = 0;
  int _outWindowSecond = 0;
  int _outWindowBytes = 0;
  bool _closing = false;

  @override
  Stream<Uint8List> get messages => _frames.stream;
  @override
  bool get open => !_closing && _socket.readyState == WebSocket.open;
  @override
  int? get closeCode => _socket.closeCode;
  @override
  String? get closeReason => _socket.closeReason;

  void start() {
    _incoming ??= _socket.listen(
      _onFrame,
      onError: (Object _) => _frames.addError(Object()),
      onDone: _frames.close,
    );
  }

  void _onFrame(dynamic frame) {
    final bytes = switch (frame) {
      Uint8List bytes => bytes,
      List<int> bytes => Uint8List.fromList(bytes),
      String text => Uint8List.fromList(utf8.encode(text)),
      _ => null,
    };
    if (_closing || bytes == null) return;
    final size = bytes.length;
    if (size > maxMessageBytes) {
      unawaited(close(1009, 'Message too large'));
      return;
    }
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (nowSec != _windowSecond) {
      _windowSecond = nowSec;
      _windowCount = 0;
      _windowBytes = 0;
    }
    _windowCount++;
    _windowBytes += size;
    if (_windowCount > maxMessagesPerSecond ||
        _windowBytes > maxBytesPerSecond) {
      unawaited(close(1008, 'Message rate limit exceeded'));
      return;
    }
    if (!_frames.isClosed) {
      _frames.add(bytes);
    }
  }

  bool _allowOutbound(int bytes) {
    if (!open) return false;
    final nowSec = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (nowSec != _outWindowSecond) {
      _outWindowSecond = nowSec;
      _outWindowBytes = 0;
    }
    if (_outWindowBytes + bytes > maxOutboundBytesPerSecond) {
      unawaited(close(1001, 'Slow consumer'));
      return false;
    }
    _outWindowBytes += bytes;
    return true;
  }

  @override
  void send(Uint8List bytes) {
    if (!_allowOutbound(bytes.length)) return;
    try {
      _socket.add(bytes);
    } catch (_) {
      unawaited(close(1001, 'Slow consumer'));
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    _closing = true;
    await _incoming?.cancel();
    _incoming = null;
    if (!_frames.isClosed) {
      await _frames.close();
    }
    try {
      await _socket.close(code, reason);
    } catch (_) {
      // Socket may already be dead; close() must still complete.
    }
  }
}
