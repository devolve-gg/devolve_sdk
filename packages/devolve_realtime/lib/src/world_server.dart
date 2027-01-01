import 'dart:async';
import 'dart:io';
import '../engine.dart';
import 'bounded_websocket.dart';
import 'server_socket_connection.dart';

export 'server_socket_connection.dart';

/// Dedicated-process world host: binds an HTTP listener, upgrades `/play/<key>`
/// WebSocket requests, and delegates the entire peer protocol to a
/// [WorldInstance]. Player-hosted apps skip this class and drive a
/// [WorldInstance] directly with in-process or WebRTC transports.
class WorldServer {
  WorldServer(
    this.module, {
    int simulationHz = 60,
    String? worldKey,
    this.resumeGrace = const Duration(seconds: 15),
  }) : instance = WorldInstance(
          module,
          simulationHz: simulationHz,
          worldKey: worldKey,
          resumeGrace: resumeGrace,
        );
  final WorldModule module;
  final Duration resumeGrace;
  final WorldInstance instance;

  final Set<WebSocket> _pending = {};
  HttpServer? _http;
  bool _closed = false;
  int get port => _http!.port;
  Uri get localUri => Uri.parse('ws://127.0.0.1:$port/play/${instance.worldKey}');

  Future<void> start({int port = 8790, InternetAddress? address}) async {
    _http = await HttpServer.bind(address ?? InternetAddress.anyIPv4, port);
    _http!.listen(_request);
    instance.start();
  }

  Future<void> _request(HttpRequest request) async {
    if (request.uri.path != '/play/${instance.worldKey}' ||
        !WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = 404;
      await request.response.close();
      return;
    }
    if (_pending.length >= module.capacity * 2 || _closed) {
      request.response.statusCode = 503;
      await request.response.close();
      return;
    }
    final WebSocket socket;
    try {
      socket = await upgradeBoundedWebSocket(
        request,
        maxMessageBytes: 64 * 1024,
      );
    } on WebSocketException {
      return;
    }
    _pending.add(socket);
    final connection = ServerWebSocketConnection(socket);
    connection.start();
    final qp = request.uri.queryParameters;
    final done = instance
        .runTransport(
          connection,
          session: qp['session'],
        )
        .whenComplete(() => _pending.remove(socket));
    // The instance closes the socket on protocol errors and resume-replacement.
    unawaited(done);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await instance.close(); // closes peer transports with 1001
    await _http?.close(force: true);
  }
}
