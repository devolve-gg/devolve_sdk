part of 'api.dart';

@JSExport()
class SessionFactory {
  JSPromise<SessionRef> join(SessionOptions options) =>
      _promise(() => _join(options));
}

Future<SessionRef> _join(
  SessionOptions options, {
  Uri? invitedUrl,
  lf.RealtimeEndpointPolicy? policy,
  Future<Uri> Function()? refresh,
}) async {
  final destinations = policy ?? _policy(options);
  final url = invitedUrl ?? _target(options, destinations);
  final ttl = Duration(milliseconds: options.joinTimeoutMs ?? 5000);
  final factory = options.socketFactory;
  var latestUrl = url;
  if (options.refreshJoinToken case final callback?) {
    refresh = () async {
      destinations.requireTrusted(latestUrl);
      final token = (await callback.call(null).toDart)?.toDart;
      if (token != null && token.isNotEmpty) {
        latestUrl = _withToken(latestUrl, token);
      }
      return latestUrl;
    };
  }
  final client = lf.WorldClient(
    uri: url,
    allowedRealtimeOrigins: destinations.origins,
    ticketRefresher: refresh,
    joinTimeout: ttl,
    reconnectWindow: const Duration(seconds: 15),
    transportConnector: factory == null
        ? null
        : (uri) => web_socket.WebSocketGameConnection.fromSocket(
            factory.call(
              null,
              uri.toString(),
              SocketOptions(_jsObject({'origin': ?options.origin})),
            ),
          ),
  );
  final world = Session(client);
  try {
    await client.connect().timeout(ttl);
  } catch (_) {
    await client.close();
    rethrow;
  }
  return SessionRef(createJSInteropWrapper(world));
}

Uri _target(SessionOptions options, lf.RealtimeEndpointPolicy policy) {
  final url = options.url;
  if (url != null && (options.host != null || options.worldKey != null)) {
    throw ArgumentError('Provide either url or host and worldKey');
  }
  if (url == null && (options.host == null || options.worldKey == null)) {
    throw ArgumentError('Provide either url or host and worldKey');
  }
  final Uri target;
  if (url != null) {
    final parsed = Uri.parse(url);
    target = switch (parsed.scheme) {
      'http' => parsed.replace(scheme: 'ws'),
      'https' => parsed.replace(scheme: 'wss'),
      _ => parsed,
    };
  } else {
    target = lf.WorldInvite.forWorld(
      nodeUrl: Uri.parse(options.host!),
      worldKey: options.worldKey!,
    ).url;
  }
  if (!target.hasAuthority ||
      !const {'ws', 'wss'}.contains(target.scheme) ||
      lf.WorldInvite(url: target).worldKey.isEmpty) {
    throw ArgumentError('Expected a play URL with a valid world key');
  }
  final token = options.joinToken;
  if (token == null) return target;
  policy.requireTrusted(target);
  return _withToken(target, token);
}

lf.RealtimeEndpointPolicy _policy(
  SessionOptions options, {
  Uri? defaultOrigin,
}) {
  final configured = options.allowedRealtimeOrigins?.toDart;
  return lf.RealtimeEndpointPolicy(
    configured != null && configured.isNotEmpty
        ? configured.map((s) => s.toDart)
        : [if (defaultOrigin != null) defaultOrigin.origin],
  );
}

Uri _withToken(Uri url, String token) =>
    url.replace(queryParameters: {...url.queryParameters, 'ticket': token});

@JSExport()
class Session {
  Session(this._client) {
    _client.onEvent = _onEvent;
    _messages = _client.messages.listen(_onBytes);
  }

  final lf.WorldClient _client;
  final _preListenerFrames = Queue<Uint8List>();
  final _binaries = <BytesListener>{};
  final _events = <SessionEventListener>{};
  late final StreamSubscription<Uint8List> _messages;
  Future<void>? _closing;
  bool _terminalEvent = false;

  void sendBytes(JSUint8Array payload) {
    if (_client.closed) throw StateError('Session is closed');
    _client.sendBytes(payload.toDart);
  }

  Unsubscribe onBytes(BytesListener listener) {
    final unsubscribe = _subscribe(_binaries, listener);
    while (_preListenerFrames.isNotEmpty && _binaries.isNotEmpty) {
      _deliverBytes(_preListenerFrames.removeFirst());
    }
    return unsubscribe;
  }

  Unsubscribe onEvent(SessionEventListener listener) =>
      _subscribe(_events, listener);

  void dropConnection() => _client.dropConnection();

  JSPromise<JSAny?> close() {
    return _promise(() async {
      await (_closing ??= _close());
      return null;
    });
  }

  Future<void> _close() async {
    _preListenerFrames.clear();
    await _messages.cancel();
    await _client.close();
  }

  void _onBytes(Uint8List bytes) {
    if (_binaries.isEmpty) {
      if (_preListenerFrames.length == lf.WorldClient.maxPreListenerFrames) {
        _preListenerFrames.removeFirst();
      }
      _preListenerFrames.addLast(bytes);
      return;
    }
    _deliverBytes(bytes);
  }

  void _deliverBytes(Uint8List bytes) {
    final wrapped = bytes.toJS;
    for (final listener in _binaries.toList()) {
      _notify(() => listener.call(null, wrapped));
    }
  }

  void _onEvent(Map<String, dynamic> event) {
    if (event['kind'] == ClosedEvent.kind) {
      if (_terminalEvent) return;
      _terminalEvent = true;
    }
    final value = SessionEvent(_jsObject(event));
    for (final listener in _events.toList()) {
      _notify(() => listener.call(null, value));
    }
  }
}

Unsubscribe _subscribe<T>(Set<T> listeners, T listener) {
  listeners.add(listener);
  return Unsubscribe(
    (() {
      listeners.remove(listener);
    }).toJS,
  );
}

@JS('console.error')
external void _logListenerError(String message);

void _notify(void Function() send) {
  try {
    send();
  } catch (error) {
    _logListenerError('Devolve listener failed: $error');
  }
}
