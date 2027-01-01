import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'connection.dart';

final class WebSocketGameConnection implements GameConnection {
  WebSocketGameConnection(this._socket);
  final WebSocket _socket;
  static Future<GameConnection> connect(
    Uri uri, {
    Iterable<String>? protocols,
  }) async {
    final client = _UpgradeClient();
    try {
      final socket = await WebSocket.connect(
        uri.toString(),
        protocols: protocols,
        customClient: client,
      );
      socket.pingInterval = const Duration(seconds: 5);
      return WebSocketGameConnection(socket);
    } finally {
      client.close();
    }
  }

  @override
  Stream<Uint8List> get messages => _socket.map(
    (frame) => switch (frame) {
      Uint8List bytes => bytes,
      ByteBuffer buffer => buffer.asUint8List(),
      List<int> bytes => Uint8List.fromList(bytes),
      String text => Uint8List.fromList(utf8.encode(text)),
      _ => throw const FormatException('Invalid WebSocket frame'),
    },
  );
  @override
  bool get open => _socket.readyState == WebSocket.open;
  @override
  int? get closeCode => _socket.closeCode;
  @override
  String? get closeReason => _socket.closeReason;
  @override
  void send(Uint8List bytes) => _socket.add(bytes);
  @override
  Future<void> close([int? code, String? reason]) =>
      _socket.close(code, reason);
}

/// WebSocket.connect performs the handshake with HttpClient.openUrl.
/// A redirect must never forward the URL credentials or tab subprotocol.
final class _UpgradeClient implements HttpClient {
  final _client = HttpClient();

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = await _client.openUrl(method, url);
    request.followRedirects = false;
    return request;
  }

  @override
  void close({bool force = false}) => _client.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
