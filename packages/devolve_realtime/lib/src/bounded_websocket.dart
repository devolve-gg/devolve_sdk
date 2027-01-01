import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

const _webSocketGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

/// Upgrades [request] to a WebSocket without `permessage-deflate` and wraps
/// the underlying TCP socket in an RFC 6455 frame-header inspector that
/// immediately destroys the socket if any frame or fragmented message declares
/// more than [maxMessageBytes] bytes — before `dart:io` buffers the payload.
Future<WebSocket> upgradeBoundedWebSocket(
  HttpRequest request, {
  required int maxMessageBytes,
  String? protocol,
}) async {
  if (!WebSocketTransformer.isUpgradeRequest(request)) {
    throw const WebSocketException('Not a WebSocket upgrade request');
  }
  final key = request.headers.value('sec-websocket-key')?.trim();
  if (key == null || key.isEmpty) {
    throw const WebSocketException('Missing Sec-WebSocket-Key header');
  }
  final version = request.headers.value('sec-websocket-version')?.trim();
  if (version != '13') {
    throw const WebSocketException('Unsupported Sec-WebSocket-Version');
  }

  final accept = base64.encode(
    crypto.sha1.convert(utf8.encode('$key$_webSocketGuid')).bytes,
  );

  final response = request.response;
  response.statusCode = HttpStatus.switchingProtocols;
  response.headers.set(HttpHeaders.upgradeHeader, 'websocket');
  response.headers.set(HttpHeaders.connectionHeader, 'Upgrade');
  response.headers.set('Sec-WebSocket-Accept', accept);
  if (protocol != null && protocol.isNotEmpty) {
    response.headers.set('Sec-WebSocket-Protocol', protocol);
  }
  // Explicitly omit Sec-WebSocket-Extensions so permessage-deflate is never
  // negotiated.

  final rawSocket = await response.detachSocket(writeHeaders: true);
  final bounded = BoundedWebSocketSocket(
    rawSocket,
    maxMessageBytes: maxMessageBytes,
    requireMasked: true,
  );
  return WebSocket.fromUpgradedSocket(
    bounded,
    protocol: protocol,
    serverSide: true,
    compression: CompressionOptions.compressionOff,
  );
}

/// Wraps a detached [Socket] to inspect incoming RFC 6455 frame headers before
/// forwarding bytes to `WebSocket.fromUpgradedSocket`. If a frame or
/// fragmented message declares a length exceeding [maxMessageBytes], the
/// underlying socket is destroyed immediately without buffering the payload.
final class BoundedWebSocketSocket extends Stream<Uint8List> implements Socket {
  BoundedWebSocketSocket(
    this._inner, {
    required this.maxMessageBytes,
    required this.requireMasked,
  });

  final Socket _inner;
  final int maxMessageBytes;
  final bool requireMasked;

  // RFC 6455 header parser state.
  final _headerBuf = Uint8List(14);
  int _headerPos = 0;
  int _headerNeeded = 2;
  int _remainingPayload = 0;
  int _accumulatedFragments = 0;
  bool _inFragmentedMessage = false;
  bool _violated = false;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    late StreamSubscription<Uint8List> sub;
    final controller = StreamController<Uint8List>(
      sync: true,
      onCancel: () => sub.cancel(),
      onPause: () => sub.pause(),
      onResume: () => sub.resume(),
    );
    sub = _inner.listen(
      (chunk) {
        if (_violated) return;
        if (!_inspectChunk(chunk)) {
          _violated = true;
          _inner.destroy();
          if (!controller.isClosed) {
            controller.addError(
              const WebSocketException('WebSocket frame exceeds limit'),
            );
            unawaited(controller.close());
          }
          return;
        }
        if (!controller.isClosed) {
          controller.add(chunk);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!controller.isClosed) controller.addError(error, stack);
      },
      onDone: () {
        if (!controller.isClosed) unawaited(controller.close());
      },
      cancelOnError: cancelOnError,
    );
    return controller.stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  bool _inspectChunk(Uint8List chunk) {
    var offset = 0;
    final len = chunk.length;
    while (offset < len) {
      if (_remainingPayload > 0) {
        final skip = len - offset;
        if (skip <= _remainingPayload) {
          _remainingPayload -= skip;
          return true;
        }
        offset += _remainingPayload;
        _remainingPayload = 0;
        continue;
      }

      // Accumulate header bytes.
      final take = (_headerNeeded - _headerPos).clamp(0, len - offset);
      for (var i = 0; i < take; i++) {
        _headerBuf[_headerPos++] = chunk[offset++];
      }
      if (_headerPos < _headerNeeded) {
        return true;
      }

      if (_headerNeeded == 2) {
        final b0 = _headerBuf[0];
        final b1 = _headerBuf[1];
        // No extensions negotiated: RSV1/RSV2/RSV3 must be 0.
        if ((b0 & 0x70) != 0) return false;
        final masked = (b1 & 0x80) != 0;
        if (requireMasked && !masked) return false;
        final len7 = b1 & 0x7f;
        final extBytes = len7 == 126 ? 2 : (len7 == 127 ? 8 : 0);
        final maskBytes = masked ? 4 : 0;
        final totalHeader = 2 + extBytes + maskBytes;
        if (totalHeader > 2) {
          _headerNeeded = totalHeader;
          continue;
        }
      }

      // Complete header available in _headerBuf[0.._headerNeeded).
      final b0 = _headerBuf[0];
      final b1 = _headerBuf[1];
      final fin = (b0 & 0x80) != 0;
      final opcode = b0 & 0x0f;
      final len7 = b1 & 0x7f;
      int payloadLen;
      if (len7 < 126) {
        payloadLen = len7;
      } else if (len7 == 126) {
        payloadLen = (_headerBuf[2] << 8) | _headerBuf[3];
      } else {
        // RFC 6455: most significant bit must be 0; reject any huge 64-bit length.
        if ((_headerBuf[2] & 0x80) != 0) return false;
        // Reject immediately if upper 32 bits are non-zero (over 4 GiB).
        if (_headerBuf[2] != 0 ||
            _headerBuf[3] != 0 ||
            _headerBuf[4] != 0 ||
            _headerBuf[5] != 0) {
          return false;
        }
        payloadLen =
            (_headerBuf[6] << 24) |
            (_headerBuf[7] << 16) |
            (_headerBuf[8] << 8) |
            _headerBuf[9];
      }

      final isControl = opcode >= 8;
      if (isControl) {
        if (!fin || payloadLen > 125) return false;
      } else {
        if (payloadLen > maxMessageBytes) return false;
        if (opcode == 0) {
          // Continuation frame.
          if (!_inFragmentedMessage) return false;
          _accumulatedFragments += payloadLen;
          if (_accumulatedFragments > maxMessageBytes) return false;
          if (fin) {
            _inFragmentedMessage = false;
            _accumulatedFragments = 0;
          }
        } else {
          // New data frame.
          if (_inFragmentedMessage) return false;
          if (fin) {
            _accumulatedFragments = 0;
          } else {
            _inFragmentedMessage = true;
            _accumulatedFragments = payloadLen;
          }
        }
      }

      _remainingPayload = payloadLen;
      _headerPos = 0;
      _headerNeeded = 2;
    }
    return true;
  }

  // ---- Socket delegation --------------------------------------------------

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  InternetAddress get remoteAddress => _inner.remoteAddress;

  @override
  int get remotePort => _inner.remotePort;

  @override
  Encoding get encoding => _inner.encoding;

  @override
  set encoding(Encoding value) => _inner.encoding = value;

  @override
  void add(List<int> data) => _inner.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _inner.addError(error, stackTrace);

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) =>
      _inner.addStream(stream);

  @override
  Future<dynamic> close() => _inner.close();

  @override
  void destroy() => _inner.destroy();

  @override
  Future<dynamic> get done => _inner.done;

  @override
  Future<dynamic> flush() => _inner.flush();

  @override
  Uint8List getRawOption(RawSocketOption option) => _inner.getRawOption(option);

  @override
  bool setOption(SocketOption option, bool enabled) =>
      _inner.setOption(option, enabled);

  @override
  void setRawOption(RawSocketOption option) => _inner.setRawOption(option);

  @override
  void write(Object? object) => _inner.write(object);

  @override
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _inner.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _inner.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => _inner.writeln(object);
}
