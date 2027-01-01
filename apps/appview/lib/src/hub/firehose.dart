/// The atproto firehose consumer behind the games hub: one WebSocket to a
/// PDS's `com.atproto.sync.subscribeRepos` (or a relay's), every repository
/// commit decoded (header, then the message, then its blocks) and handed to
/// a sink, with the cursor kept so a restart resumes where it stopped.
///
/// The network is the catalog: nothing here writes a record. The hub
/// directory filters what it is given (docs/games_hub.md).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import 'dag_cbor.dart';

/// One operation in a commit: `create`, `update` or `delete` at
/// `<collection>/<rkey>`, the record's CID, and the record itself when the
/// commit carried it in its blocks.
final class FirehoseOp {
  const FirehoseOp({
    required this.action,
    required this.path,
    required this.cid,
    required this.record,
  });

  final String action;
  final String path;
  final String? cid;

  /// Null for deletes (and, on a feed that inlines nothing, if the block was
  /// not in the commit).
  final Map<String, dynamic>? record;

  String get collection => path.split('/').first;
  String get rkey => path.substring(path.indexOf('/') + 1);
}

/// A repository commit: who changed what, at which sequence number.
final class FirehoseCommit {
  const FirehoseCommit({
    required this.seq,
    required this.repo,
    required this.time,
    required this.ops,
    this.sourceOrigin,
  });

  final int seq;
  final String repo;
  final DateTime time;
  final List<FirehoseOp> ops;

  /// Optional PDS origin where blobs for [repo] live (used by multi-PDS feeds
  /// such as Jetstream; falls back to the directory's default `source`).
  final String? sourceOrigin;
}

/// What a consumer does with commits.
abstract interface class FirehoseSink {
  /// Indexes (or ignores) one commit. Throwing logs the error and moves on;
  /// the cursor still advances.
  Future<void> onCommit(FirehoseCommit commit);

  /// The cursor to resume from (null: from now).
  int? cursor();

  /// Persists the cursor after a commit was handled.
  Future<void> saveCursor(int seq);
}

/// Connects, decodes, reconnects. Backoff doubles from 1 s to 30 s between
/// failed attempts and resets on a delivered commit.
final class FirehoseConsumer {
  FirehoseConsumer({
    required this.endpoint,
    required this.sink,
    this.onIdentity,
    this.log,
    this.retryBase = const Duration(seconds: 1),
    this.retryMax = const Duration(seconds: 30),
  });

  /// `wss://host/xrpc/com.atproto.sync.subscribeRepos`; a `cursor` query
  /// parameter is added on connect.
  final Uri endpoint;
  final FirehoseSink sink;
  final void Function(String did, String? handle)? onIdentity;
  final void Function(String message)? log;
  final Duration retryBase, retryMax;

  WebSocket? _socket;
  Timer? _retry;
  int _failures = 0;
  bool _stopped = true;
  int _epoch = 0;

  /// Commits delivered since start (for the panel and tests).
  int get delivered => _delivered;
  int _delivered = 0;

  bool get connected => _socket?.readyState == WebSocket.open;

  void start() {
    if (!_stopped) return;
    _stopped = false;
    unawaited(_connect(++_epoch));
  }

  Future<void> stop() async {
    _stopped = true;
    _epoch++;
    _retry?.cancel();
    final socket = _socket;
    _socket = null;
    await socket?.close();
  }

  Future<void> _connect(int epoch) async {
    final cursor = sink.cursor();
    final uri = endpoint.replace(
      queryParameters: {if (cursor != null) 'cursor': '$cursor'},
    );
    final url = cursor == null ? uri.toString().replaceFirst(RegExp(r'\?$'), '') : uri.toString();
    try {
      final socket = _socket = await connectBoundedWebSocket(
        Uri.parse(url),
        maxMessageBytes: maxFrameBytes,
        headers: const {'User-Agent': 'devolve-hub/0.1'},
      ).timeout(const Duration(seconds: 20));
      socket.pingInterval = const Duration(seconds: 30);
      if (_stopped || epoch != _epoch) {
        await socket.close();
        return;
      }
      _failures = 0;
      log?.call('firehose: connected to $url');
      socket.listen(
        (data) => _onData(data, epoch),
        onError: (Object error) => _drop(epoch, 'error: $error'),
        onDone: () => _drop(epoch, 'closed by peer'),
        cancelOnError: true,
      );
    } catch (error) {
      _drop(epoch, 'connect failed: $error');
    }
  }

  static const int maxFrameBytes = 4 * 1024 * 1024;

  void _onData(Object data, int epoch) {
    if (epoch != _epoch) return;
    if (data is! List<int>) return;
    if (data.length > maxFrameBytes) {
      log?.call('firehose: oversized frame (${data.length} bytes), skipping');
      return;
    }
    try {
      _handle(Uint8List.fromList(data));
    } on FormatException catch (error) {
      log?.call('firehose: undecodable frame: ${error.message}');
    } catch (error) {
      // A frame the decoder tripped over must never take the node down.
      log?.call('firehose: frame not handled: $error');
    }
  }

  /// Decodes one frame and dispatches its commits.
  void _handle(Uint8List frame) {
    final (header, offset) = decodeAt(frame, 0);
    if (header is! Map || header['t'] is! String) {
      throw const FormatException('not a firehose frame');
    }
    final type = header['t'] as String;
    if (type == '!info') {
      log?.call('firehose: info ${header['message'] ?? ''}');
      return;
    }
    if (type == '-error') {
      log?.call(
        'firehose: error ${header['error'] ?? ''} ${header['message'] ?? ''}',
      );
      return;
    }
    if (type == '#identity' || type == '#handle') {
      final (event, _) = decodeAt(frame, offset);
      if (event is Map && event['did'] is String && event['seq'] is int) {
        onIdentity?.call(event['did'] as String, event['handle'] as String?);
        unawaited(
          sink
              .saveCursor(event['seq'] as int)
              .catchError(
                (Object e) =>
                    log?.call('firehose: identity cursor not saved: $e'),
              ),
        );
      }
      return;
    }
    // '#' (older repos) and '#commit' carry a repository commit; the
    // '#identity', '#account', … variants do not.
    if (type != '#' && type != '#commit') return;
    final (message, _) = decodeAt(frame, offset);
    if (message is! Map) {
      throw const FormatException('commit frame without a message');
    }
    final seq = message['seq'], repo = message['repo'];
    if (seq is! int || repo is! String) {
      throw const FormatException('commit without seq/repo');
    }
    final blocks = message['blocks'];
    final decoded = blocks is Uint8List
        ? decodeBlockArray(blocks)
        : const <String, Map<String, dynamic>>{};
    final rawOps = message['ops'];
    final ops = <FirehoseOp>[
      if (rawOps is List)
        for (final op in rawOps)
          if (op is Map && op['action'] is String && op['path'] is String)
            FirehoseOp(
              action: op['action'] as String,
              path: op['path'] as String,
              cid: _cid(op['cid']),
              record: _record(op, decoded),
            ),
    ];
    final time =
        DateTime.tryParse(message['time'] as String? ?? '') ??
        DateTime.now().toUtc();
    final commit = FirehoseCommit(seq: seq, repo: repo, time: time, ops: ops);
    _delivered++;
    unawaited(_dispatch(commit));
  }

  /// A CID as the wire carries it: a string, or a tag-42 link the decoder
  /// renders as `{r'$link': cid}`.
  static String? _cid(Object? value) => switch (value) {
        String() => value,
        Map() => (value[r'$link'] ?? value['/']) as String?,
        _ => null,
      };

  static Map<String, dynamic>? _record(
    Map op,
    Map<String, Map<String, dynamic>> blocks,
  ) {
    if (op['action'] == 'delete') return null;
    // Newer repos inline the record in the op; otherwise it is in the blocks.
    final inlined = op['record'];
    if (inlined is Map<String, dynamic>) return inlined;
    final cid = _cid(op['cid']);
    return cid == null ? null : blocks[cid];
  }

  Future<void> _dispatch(FirehoseCommit commit) async {
    try {
      await sink.onCommit(commit);
    } catch (error) {
      log?.call('firehose: commit ${commit.seq} not indexed: $error');
    }
    try {
      await sink.saveCursor(commit.seq);
    } catch (error) {
      log?.call('firehose: cursor not saved: $error');
    }
  }

  void _drop(int epoch, String why) {
    if (epoch != _epoch || _stopped) return;
    _socket = null;
    _failures++;
    final delay = retryBase * pow(2, min(_failures, 10));
    final wait = delay > retryMax ? retryMax : delay;
    log?.call('firehose: $why; reconnecting in ${wait.inSeconds}s');
    _retry?.cancel();
    _retry = Timer(wait, () => unawaited(_connect(++_epoch)));
  }
}

/// Convenience for logs that go to stderr.
void stderrLog(String message) => stderr.writeln('hub: $message');

/// Decodes a frame for tests and tools: the header map and the message.
(Map<String, dynamic>, Map<String, dynamic>?) decodeFrame(Uint8List frame) {
  final (raw, offset) = decodeAt(frame, 0);
  final header = Map<String, dynamic>.from(raw as Map);
  final type = header['t'];
  if (type != '#' && type != '#commit') return (header, null);
  final (message, _) = decodeAt(frame, offset);
  return (header, Map<String, dynamic>.from(message as Map));
}

/// The JSON a commit's record decodes to, for tests.
String frameJson(Uint8List frame) => jsonEncode(decodeFrame(frame).$2);

const _wsGuid = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

/// Connects an outbound WebSocket without `permessage-deflate` and rejects
/// server frames whose RFC 6455 header declares more than [maxMessageBytes]
/// before `dart:io` buffers the payload.
Future<WebSocket> connectBoundedWebSocket(
  Uri uri, {
  required int maxMessageBytes,
  Map<String, String>? headers,
}) async {
  final httpScheme = uri.scheme == 'wss' ? 'https' : 'http';
  final httpUri = uri.replace(scheme: httpScheme);
  final client = HttpClient();
  try {
    final request = await client.openUrl('GET', httpUri);
    final rng = Random.secure();
    final key = base64.encode(List.generate(16, (_) => rng.nextInt(256)));
    request.headers.set(HttpHeaders.connectionHeader, 'Upgrade');
    request.headers.set(HttpHeaders.upgradeHeader, 'websocket');
    request.headers.set('Sec-WebSocket-Key', key);
    request.headers.set('Sec-WebSocket-Version', '13');
    headers?.forEach((k, v) => request.headers.set(k, v));
    final response = await request.close();
    if (response.statusCode != HttpStatus.switchingProtocols) {
      await response.drain<void>();
      throw WebSocketException(
        'Unexpected WebSocket upgrade status ${response.statusCode}',
      );
    }
    final expectedAccept = base64.encode(
      crypto.sha1.convert(utf8.encode('$key$_wsGuid')).bytes,
    );
    if (response.headers.value('sec-websocket-accept')?.trim() !=
        expectedAccept) {
      throw const WebSocketException('Invalid Sec-WebSocket-Accept header');
    }
    final rawSocket = await response.detachSocket();
    final bounded = _BoundedClientSocket(
      rawSocket,
      maxMessageBytes: maxMessageBytes,
    );
    return WebSocket.fromUpgradedSocket(
      bounded,
      serverSide: false,
      compression: CompressionOptions.compressionOff,
    );
  } finally {
    client.close(force: false);
  }
}

final class _BoundedClientSocket extends Stream<Uint8List> implements Socket {
  _BoundedClientSocket(this._inner, {required this.maxMessageBytes});

  final Socket _inner;
  final int maxMessageBytes;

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
        if (!_inspect(chunk)) {
          _violated = true;
          _inner.destroy();
          if (!controller.isClosed) {
            controller.addError(
              const WebSocketException('Firehose frame exceeds limit'),
            );
            unawaited(controller.close());
          }
          return;
        }
        if (!controller.isClosed) controller.add(chunk);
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

  bool _inspect(Uint8List chunk) {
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
      final take = (_headerNeeded - _headerPos).clamp(0, len - offset);
      for (var i = 0; i < take; i++) {
        _headerBuf[_headerPos++] = chunk[offset++];
      }
      if (_headerPos < _headerNeeded) return true;
      if (_headerNeeded == 2) {
        final b0 = _headerBuf[0];
        final b1 = _headerBuf[1];
        if ((b0 & 0x70) != 0) return false;
        final masked = (b1 & 0x80) != 0;
        final len7 = b1 & 0x7f;
        final extBytes = len7 == 126 ? 2 : (len7 == 127 ? 8 : 0);
        final totalHeader = 2 + extBytes + (masked ? 4 : 0);
        if (totalHeader > 2) {
          _headerNeeded = totalHeader;
          continue;
        }
      }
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
        if ((_headerBuf[2] & 0x80) != 0 ||
            _headerBuf[2] != 0 ||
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
      if (opcode >= 8) {
        if (!fin || payloadLen > 125) return false;
      } else {
        if (payloadLen > maxMessageBytes) return false;
        if (opcode == 0) {
          if (!_inFragmentedMessage) return false;
          _accumulatedFragments += payloadLen;
          if (_accumulatedFragments > maxMessageBytes) return false;
          if (fin) {
            _inFragmentedMessage = false;
            _accumulatedFragments = 0;
          }
        } else {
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
