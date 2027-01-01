import 'dart:async';
import 'dart:typed_data';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:devolve_realtime/client.dart';
import 'package:web/web.dart' as web;

import 'design_mode.dart';

void Function(AgentPairing?)? connectHostedDesignMode(
  DesignModeController controller,
) {
  final host = globalContext['devolve'];
  if (!host.isA<JSObject>()) return null;
  final connect = (host as JSObject)['connectDesignMode'];
  if (!connect.isA<JSFunction>()) return null;
  final channel = web.MessageChannel();
  final port = channel.port1;
  Future<void> handleMessage(web.MessageEvent event) async {
    if (!event.data.isA<JSString>()) return;
    try {
      switch ((event.data as JSString).toDart) {
        case 'enter':
          await controller.enter();
        case 'exit':
          await controller.exit();
          port.postMessage('disconnected'.toJS);
      }
    } catch (_) {
      port.postMessage('error'.toJS);
    }
  }

  port.onmessage = ((web.MessageEvent event) {
    unawaited(handleMessage(event));
  }).toJS;
  host.callMethod('connectDesignMode'.toJS, channel.port2);
  return (pairing) {
    port.postMessage(
      pairing == null
          ? 'disconnected'.toJS
          : {
              'endpoint': pairing.endpoint.toString(),
              'bearer': pairing.bearer,
            }.jsify(),
    );
  };
}

AgentSocketConnector? hostedDesignSocket(Uri relay) {
  final host = globalContext['devolve'];
  if (!host.isA<JSObject>()) return null;
  final api = host as JSObject;
  final origin = api['realtimeOrigin'];
  if (!api['openDesignSocket'].isA<JSFunction>() ||
      !origin.isA<JSString>() ||
      (origin as JSString).toDart != relay.origin) {
    return null;
  }
  return (uri, {protocols}) async {
    final channel = web.MessageChannel();
    final connection = _HostedDesignSocket(channel.port1);
    try {
      api.callMethod(
        'openDesignSocket'.toJS,
        uri.pathSegments.last.toJS,
        protocols!.last.toJS,
        uri.queryParameters['start']!.toJS,
        channel.port2,
      );
      await connection.ready.future.timeout(const Duration(seconds: 8));
      return connection;
    } catch (_) {
      await connection.close();
      rethrow;
    }
  };
}

final class _HostedDesignSocket implements GameConnection {
  _HostedDesignSocket(this._port) {
    _port.onmessage = ((web.MessageEvent event) {
      final data = event.data;
      if (data.isA<JSArrayBuffer>()) {
        _messages.add((data as JSArrayBuffer).toDart.asUint8List());
      } else if (data.isA<JSString>()) {
        switch ((data as JSString).toDart) {
          case 'open':
            _open = true;
            ready.complete();
          case 'closed':
            if (!ready.isCompleted) {
              ready.completeError(StateError('Agent relay unavailable.'));
            }
            _shutdown();
        }
      }
    }).toJS;
  }

  final web.MessagePort _port;
  final ready = Completer<void>();
  final _messages = StreamController<Uint8List>();
  bool _open = false;

  @override
  Stream<Uint8List> get messages => _messages.stream;
  @override
  bool get open => _open;
  @override
  int? get closeCode => null;
  @override
  String? get closeReason => null;

  @override
  void send(Uint8List bytes) {
    if (_open) _port.postMessage(bytes.toJS);
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (_messages.isClosed) return;
    _port.postMessage('close'.toJS);
    _shutdown();
  }

  void _shutdown() {
    _open = false;
    _port.close();
    unawaited(_messages.close());
  }
}
