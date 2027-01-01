import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:devolve_atproto/player_service_auth.dart';
import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

import '../records/public_records.dart';
import 'browser_public_oauth.dart';

const browserOAuthBridgeType = 'devolve:browser-player-oauth';

/// Serves one sandboxed game's player session over its private message port.
Future<void> serveBrowserPlayerOAuth(
  web.MessagePort port, {
  required Uri clientId,
  required Uri appView,
  required String handle,
}) async {
  try {
    final grant = await openPublicPlayerOAuth(
      clientId: clientId,
      appView: appView,
      handle: handle,
      launchPage: clientId.resolve(playerOAuthCallbackPath),
    );
    port.onmessage = ((web.MessageEvent event) {
      unawaited(_serveRequest(port, grant, event.data));
    }).toJS;
    port.postMessage(
      {
        'did': grant.did,
        'pds': grant.pds.toString(),
        'session': grant.appViewSession,
      }.jsify(),
    );
  } catch (error) {
    port.postMessage({'error': error.toString()}.jsify());
    port.close();
  }
}

Future<void> _serveRequest(
  web.MessagePort port,
  BrowserPlayerGrant grant,
  JSAny? data,
) async {
  if (!data.isA<JSObject>()) return;
  final request = data as JSObject;
  final action = request['action'];
  if (action.isA<JSString>() && (action as JSString).toDart == 'close') {
    grant.close();
    port.close();
    return;
  }
  final id = request['id'];
  if (!id.isA<JSNumber>()) return;
  final reply = JSObject()..['id'] = id;
  try {
    final method = (request['method'] as JSString).toDart;
    final url = Uri.parse((request['url'] as JSString).toDart);
    final contentType = (request['contentType'] as JSString?)?.toDart;
    final input = http.Request(method, url)
      ..bodyBytes = (request['body'] as JSUint8Array).toDart;
    if (contentType != null) input.headers['Content-Type'] = contentType;
    final response = await grant.send(input);
    final body = await response.stream.toBytes();
    reply['status'] = response.statusCode.toJS;
    reply['contentType'] = response.headers['content-type']?.toJS;
    reply['body'] = body.toJS;
  } catch (error) {
    reply['error'] = error.toString().toJS;
  }
  port.postMessage(reply);
}

Future<PlayerSession> browserPlayerFromHost(Uri host, String handle) async {
  final parent = web.window.parent;
  if (parent == null)
    throw StateError('The Game CDN player shell is unavailable.');
  final channel = web.MessageChannel();
  final bridge = BrowserPlayerBridgeClient(channel.port1);
  try {
    parent.postMessage(
      {'type': browserOAuthBridgeType, 'handle': handle}.jsify(),
      host.origin.toJS,
      [channel.port2].toJS,
    );
    final session = await bridge.session.future.timeout(
      const Duration(minutes: 6),
    );
    return PlayerSession.authorized(
      did: session.did,
      pdsUrl: session.pds,
      handle: handle,
      appViewSession: session.bearer,
      client: bridge,
    );
  } catch (_) {
    bridge.close();
    rethrow;
  }
}

/// HTTP adapter for the facade's existing record, upload and migration APIs.
final class BrowserPlayerBridgeClient extends http.BaseClient {
  BrowserPlayerBridgeClient(this._port) {
    _port.onmessage = ((web.MessageEvent event) {
      final data = event.data;
      if (data.isA<JSObject>()) _receive(data as JSObject);
    }).toJS;
  }

  final web.MessagePort _port;
  final session = Completer<({String did, Uri pds, String bearer})>();
  final _pending = <int, Completer<http.StreamedResponse>>{};
  var _next = 0;
  bool _closed = false;

  void _receive(JSObject data) {
    final failure = (data['error'] as JSString?)?.toDart;
    if (!session.isCompleted) {
      if (failure != null) {
        session.completeError(StateError(failure));
      } else {
        session.complete((
          did: (data['did'] as JSString).toDart,
          pds: Uri.parse((data['pds'] as JSString).toDart),
          bearer: (data['session'] as JSString).toDart,
        ));
      }
      return;
    }
    final id = (data['id'] as JSNumber?)?.toDartInt;
    final pending = _pending.remove(id);
    if (pending == null) return;
    if (failure != null) {
      pending.completeError(StateError(failure));
      return;
    }
    final contentType = (data['contentType'] as JSString?)?.toDart;
    pending.complete(
      http.StreamedResponse(
        Stream.value((data['body'] as JSUint8Array).toDart),
        (data['status'] as JSNumber).toDartInt,
        headers: {'content-type': ?contentType},
      ),
    );
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (_closed || request is! http.Request) {
      throw StateError('The player repository channel is unavailable.');
    }
    final id = _next++;
    final response = _pending[id] = Completer<http.StreamedResponse>();
    final body = request.bodyBytes.toJS;
    final message = JSObject()
      ..['id'] = id.toJS
      ..['method'] = request.method.toJS
      ..['url'] = request.url.toString().toJS
      ..['body'] = body
      ..['contentType'] = request.headers['content-type']?.toJS;
    try {
      _port.postMessage(message);
      return await response.future.timeout(const Duration(seconds: 90));
    } finally {
      _pending.remove(id);
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _port.postMessage({'action': 'close'}.jsify());
    _port.close();
    for (final pending in _pending.values) {
      pending.completeError(StateError('The player session was closed.'));
    }
    _pending.clear();
  }
}
