import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';
import 'package:web/web.dart' as web;
import 'connection.dart';

final class WebSocketGameConnection implements GameConnection {
  WebSocketGameConnection._(this._socket) {
    _socket.binaryType = 'arraybuffer';
    _socket.addEventListener(
      'message',
      ((web.MessageEvent e) {
        final data = e.data;
        if (data.isA<JSString>()) {
          _messages.add(
            Uint8List.fromList(utf8.encode((data as JSString).toDart)),
          );
        } else if (data.isA<JSArrayBuffer>()) {
          _messages.add((data as JSArrayBuffer).toDart.asUint8List());
        }
      }).toJS,
    );
    _socket.addEventListener(
      'close',
      ((web.CloseEvent e) {
        _closeCode = e.code;
        _closeReason = e.reason;
        if (!_ready.isCompleted) {
          _ready.completeError(StateError('Connection closed'));
        }
        unawaited(_messages.close());
      }).toJS,
    );
    _socket.addEventListener(
      'error',
      ((web.Event _) {
        final error = StateError('WebSocket connection failed');
        if (!_ready.isCompleted) _ready.completeError(error);
        if (_messages.hasListener) _messages.addError(error);
      }).toJS,
    );
    _socket.addEventListener(
      'open',
      ((web.Event _) {
        if (!_ready.isCompleted) _ready.complete();
      }).toJS,
    );
  }
  final web.WebSocket _socket;
  final _ready = Completer<void>();
  final _messages = StreamController<Uint8List>();
  int? _closeCode;
  String? _closeReason;

  static Future<GameConnection> connect(
    Uri uri, {
    Iterable<String>? protocols,
  }) async {
    return fromSocket(
      web.WebSocket(
        uri.toString(),
        (protocols ?? const <String>[]).map((s) => s.toJS).toList().toJS,
      ),
    );
  }

  /// Connects through a caller-provided WHATWG WebSocket.
  static Future<GameConnection> fromSocket(web.WebSocket socket) async {
    final connection = WebSocketGameConnection._(socket);
    if (socket.readyState == web.WebSocket.OPEN) connection._ready.complete();
    try {
      await connection._ready.future.timeout(const Duration(seconds: 8));
      return connection;
    } catch (_) {
      await connection.close();
      rethrow;
    }
  }

  @override
  Stream<Uint8List> get messages => _messages.stream;
  @override
  bool get open => _socket.readyState == web.WebSocket.OPEN;
  @override
  int? get closeCode => _closeCode;
  @override
  String? get closeReason => _closeReason;
  @override
  void send(Uint8List bytes) {
    if (open) _socket.send(bytes.toJS);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    _closeCode ??= code ?? 1000;
    _closeReason ??= reason ?? '';
    _socket.close(code ?? 1000, reason ?? '');
  }
}
