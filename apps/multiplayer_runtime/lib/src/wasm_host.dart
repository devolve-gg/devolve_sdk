import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_realtime/devolve_realtime.dart'
    show SlotMask, WorldException;

import 'common.dart';
import 'wasm_ipc.dart';

class WasmFailure implements Exception {
  WasmFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class WasmStepResult {
  const WasmStepResult({
    required this.flags,
    required this.targets,
    required this.kicks,
    this.wakeAtMs = 0,
    required this.output,
    required this.records,
  });

  final int flags;
  final SlotMask targets;
  final SlotMask kicks;
  final int wakeAtMs;
  final Uint8List output;
  final Uint8List records;
}

/// Length-prefixed binary pipe client for one `devolve-wasm-host` child process.
///
/// Frame wire format: `[u32_le payload_len, u8 frame_type, ...payload]`.
/// - `0x01`: JSON control request/reply (`validate`, `open-instance`, `restore-instance`, `close-instance`, `run`)
/// - `0x02`: Binary `on_step` request (`[u32_le instance_id, i32_le tick, u64_le now_ms, ...batch]`)
/// - `0x03`: Binary `on_step` reply (36-byte header, output, records)
class WasmHost {
  WasmHost(this.binary, {this.maxInstances = 64, this.requireSandbox = false});
  final String binary;
  final int maxInstances;
  final bool requireSandbox;

  final _serial = Serial();
  Process? _process;
  _BinaryFrameReader? _reader;
  var _closed = false;

  Future<void> start() => _serial.run(() async {
    if (_closed) throw WasmFailure('The Wasm host is closed.');
    if (_process == null) await _start();
  });

  Future<void> _start() async {
    final process = await Process.start(binary, [
      '--max-instances',
      '$maxInstances',
    ], includeParentEnvironment: false);
    _process = process;
    unawaited(process.stderr.drain<void>());
    _reader = _BinaryFrameReader(process.stdout);
    if (requireSandbox || Platform.isLinux) {
      // Check every process, including restarts, before sending any module.
      // An old host that ignores new startup flags must fail this handshake.
      try {
        _writeFrame(
          process.stdin,
          wasmFrameJson,
          utf8.encode('{"type":"sandbox"}'),
        );
        await process.stdin.flush();
        final frame = await _reader!.readFrame().timeout(
          const Duration(seconds: 5),
        );
        final reply = object(jsonDecode(utf8.decode(frame.payload)));
        if (frame.kind != wasmFrameJson ||
            reply['type'] != 'result' ||
            reply['value'] != 'linux-seccomp-v1') {
          throw const FormatException();
        }
      } catch (_) {
        await _stop();
        throw WasmFailure('The Wasm host requires Linux seccomp isolation.');
      }
    }
  }

  Future<Object?> request(Json input) => _serial.run(() async {
    if (_closed) throw WasmFailure('The Wasm host is closed.');
    if (_process == null) await _start();
    final process = _process!;
    final reader = _reader!;
    try {
      final body = Uint8List.fromList(utf8.encode(jsonEncode(input)));
      _writeFrame(process.stdin, wasmFrameJson, body);
      await process.stdin.flush();
      final reply = await reader.readFrame().timeout(
        const Duration(seconds: 35),
      );
      if (reply.kind != wasmFrameJson) {
        throw const FormatException('Unexpected binary reply for JSON request');
      }
      final decoded = object(jsonDecode(utf8.decode(reply.payload)));
      switch (decoded['type']) {
        case 'result':
          return decoded['value'];
        case 'error':
          throw WasmFailure(string(decoded['message']));
        default:
          throw const FormatException('Invalid Wasm host reply');
      }
    } on WasmFailure {
      rethrow;
    } on Refused {
      rethrow;
    } catch (_) {
      await _stop();
      throw WasmFailure('The Wasm host did not complete the operation.');
    }
  });

  Future<void> openInstance(
    int instanceId,
    List<int> module, {
    Uint8List? init,
    List<Map<String, dynamic>> http = const [],
  }) async {
    await request({
      'type': 'open-instance',
      if (http.isNotEmpty)
        'http': [
          for (final r in http) [r['method'], r['url']],
        ],
      'instance': instanceId,
      'module': base64Encode(module),
      if (init != null) 'init': base64Encode(init),
    });
  }

  Future<void> restoreInstance(int instanceId, Uint8List data) async {
    await request({
      'type': 'restore-instance',
      'instance': instanceId,
      'data': base64Encode(data),
    });
  }

  Future<WasmStepResult> closeInstance(int instanceId, {int? nowMs}) async {
    final raw = await request({
      'type': 'close-instance',
      'instance': instanceId,
      if (nowMs != null) 'nowMs': nowMs,
    });
    if (raw is Map) {
      final flags = raw['flags'] is int ? raw['flags'] as int : 0;
      final recB64 = raw['records'] is String ? raw['records'] as String : '';
      return WasmStepResult(
        flags: flags,
        targets: SlotMask.none,
        kicks: SlotMask.none,
        output: Uint8List(0),
        records: recB64.isEmpty ? Uint8List(0) : base64Decode(recB64),
      );
    }
    return WasmStepResult(
      flags: 0,
      targets: SlotMask.none,
      kicks: SlotMask.none,
      output: Uint8List(0),
      records: Uint8List(0),
    );
  }

  Future<WasmStepResult> step({
    required int instanceId,
    required int nowMs,
    int tick = 0,
    Uint8List? events,
  }) => _serial.run(() async {
    if (_closed) throw WasmFailure('The Wasm host is closed.');
    if (_process == null) await _start();
    final process = _process!;
    final reader = _reader!;
    try {
      final dataLen = events?.length ?? 0;
      final req = Uint8List(wasmStepRequestHeaderSize + dataLen);
      writeWasmStepRequestHeader(ByteData.sublistView(req), (
        instanceId: instanceId,
        tick: tick,
        nowMsLo: nowMs & 0xffffffff,
        nowMsHi: (nowMs ~/ 0x100000000) & 0xffffffff,
      ));
      if (events != null && dataLen > 0) {
        req.setRange(wasmStepRequestHeaderSize, req.length, events);
      }
      _writeFrame(process.stdin, wasmFrameStepReq, req);
      await process.stdin.flush();

      final reply = await reader.readFrame().timeout(
        const Duration(seconds: 35),
      );
      final payload = reply.payload;
      if (reply.kind != wasmFrameStepReply ||
          payload.length < wasmStepReplyHeaderSize) {
        throw const FormatException('Invalid step reply frame');
      }
      final header = readWasmStepReplyHeader(ByteData.sublistView(payload));
      final outEnd = wasmStepReplyHeaderSize + header.outLen;
      if (outEnd + header.recordsLen != payload.length) {
        throw const FormatException('Corrupt step reply lengths');
      }
      final output = Uint8List.sublistView(
        payload,
        wasmStepReplyHeaderSize,
        outEnd,
      );
      if (header.status != wasmStepStatusOk) {
        throw WasmFailure(utf8.decode(output, allowMalformed: true));
      }
      return WasmStepResult(
        flags: header.flags,
        targets: SlotMask(header.targetsMaskLo, header.targetsMaskHi),
        kicks: SlotMask(header.kickMaskLo, header.kickMaskHi),
        wakeAtMs: header.wakeAtMsHi * 0x100000000 + header.wakeAtMsLo,
        output: Uint8List.fromList(output),
        records: Uint8List.fromList(Uint8List.sublistView(payload, outEnd)),
      );
    } on WasmFailure {
      rethrow;
    } on Refused {
      rethrow;
    } catch (_) {
      await _stop();
      throw WasmFailure('The Wasm host did not complete the step.');
    }
  });

  static void _writeFrame(IOSink sink, int kind, Uint8List payload) {
    final header = Uint8List(wasmFrameHeaderSize);
    writeWasmFrameHeader(ByteData.sublistView(header), (
      length: payload.length,
      kind: kind,
    ));
    sink.add(header);
    if (payload.isNotEmpty) sink.add(payload);
  }

  Future<void> _stop() async {
    final process = _process;
    final reader = _reader;
    _process = null;
    _reader = null;
    process?.kill(ProcessSignal.sigkill);
    await reader?.cancel();
    await process?.exitCode;
  }

  Future<void> close() {
    _closed = true;
    return _serial.run(_stop);
  }

  Future<void> validate(List<int> module, String profile) async {
    await request({
      'type': 'validate',
      'module': base64Encode(module),
      'profile': profile,
    });
  }

  Future<({Object? result, bool cold})> run(
    List<int> module,
    Json input, {
    bool deterministic = false,
    int? nowMs,
  }) async {
    final reply = object(
      await request({
        'type': 'run',
        'module': base64Encode(module),
        'input': input,
        'deterministic': deterministic,
        if (nowMs != null) 'nowMs': nowMs,
      }),
    );
    return (result: reply['result'], cold: reply['cold'] == true);
  }
}

/// Multi-core pool of `devolve-wasm-host` child processes.
///
/// Pins each live Wasm instance to the least-loaded host process so concurrent
/// 60 Hz simulations execute in parallel across CPU cores.
class WasmHostPool {
  WasmHostPool(
    String binary, {
    int? processes,
    int maxInstancesTotal = 256,
    int maxHttpWorlds = 16,
    bool requireSandbox = false,
  }) : _maxInstances = maxInstancesTotal,
       _maxHttpWorlds = maxHttpWorlds {
    final count = (processes ?? Platform.numberOfProcessors).clamp(1, 8);
    _validator = WasmHost(
      binary,
      maxInstances: 1,
      requireSandbox: requireSandbox,
    );
    final perHost = ((maxInstancesTotal + count - 1) ~/ count).clamp(1, 1024);
    for (var i = 0; i < count; i++) {
      _hosts.add(
        WasmHost(binary, maxInstances: perHost, requireSandbox: requireSandbox),
      );
      _loads.add(0);
    }
  }

  late final WasmHost _validator;
  bool _validating = false;
  final List<WasmHost> _hosts = [];
  final List<int> _loads = [];
  final _isolated = <WasmHost>{};
  final int _maxInstances, _maxHttpWorlds;
  bool _closed = false;

  int get size => _hosts.length;

  Future<void> start() => _hosts.first.start();

  /// Acquires the least-loaded [WasmHost] and increments its active instance count.
  WasmHost acquire({bool isolated = false}) {
    if (_closed ||
        _loads.fold(_isolated.length, (int sum, count) => sum + count) >=
            _maxInstances ||
        (isolated && _isolated.length >= _maxHttpWorlds)) {
      throw const WorldException('server_busy', 'Wasm host capacity reached.');
    }
    // HTTP responses and request authority must never share a native
    // process with another room or with the public module validator.
    if (isolated) {
      final host = WasmHost(
        _hosts.first.binary,
        maxInstances: 1,
        requireSandbox: true,
      );
      _isolated.add(host);
      return host;
    }
    var best = 0;
    for (var i = 1; i < _hosts.length; i++) {
      if (_loads[i] < _loads[best]) best = i;
    }
    _loads[best]++;
    return _hosts[best];
  }

  /// Releases a previously acquired [WasmHost] when an instance closes.
  Future<void> release(WasmHost host) async {
    if (_isolated.contains(host)) {
      try {
        await host.close();
      } finally {
        _isolated.remove(host);
      }
      return;
    }
    final idx = _hosts.indexOf(host);
    if (idx >= 0 && _loads[idx] > 0) _loads[idx]--;
  }

  Future<void> validate(List<int> module, String profile) async {
    if (_closed || _validating) throw StateError('Validation unavailable');
    _validating = true;
    try {
      await _validator.validate(module, profile);
    } finally {
      _validating = false;
    }
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait(
      [_validator, ..._hosts, ..._isolated].map((h) => h.close()),
    );
    _isolated.clear();
  }
}

class _BinaryFrameReader {
  _BinaryFrameReader(Stream<List<int>> stream) {
    _sub = stream.listen(
      _onData,
      onError: _onError,
      onDone: _onDone,
      cancelOnError: true,
    );
  }

  late final StreamSubscription<List<int>> _sub;
  final _chunks = Queue<Uint8List>();
  int _chunkOffset = 0;
  int _available = 0;
  bool _done = false;
  Object? _error;
  Completer<void>? _waiter;

  void _onData(List<int> data) {
    if (data.isEmpty) return;
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    _chunks.addLast(bytes);
    _available += bytes.length;
    _wake();
  }

  void _onError(Object err) {
    _error = err;
    _done = true;
    _wake();
  }

  void _onDone() {
    _done = true;
    _wake();
  }

  void _wake() {
    final w = _waiter;
    if (w != null && !w.isCompleted) {
      _waiter = null;
      w.complete();
    }
  }

  Future<void> _ensure(int count) async {
    while (_available < count) {
      if (_error != null) throw _error!;
      if (_done) throw const FormatException('Wasm host disconnected');
      final w = Completer<void>();
      _waiter = w;
      await w.future;
    }
  }

  Uint8List _take(int count) {
    final out = Uint8List(count);
    var written = 0;
    while (written < count) {
      final head = _chunks.first;
      final remainingInHead = head.length - _chunkOffset;
      final toCopy = (count - written) < remainingInHead
          ? (count - written)
          : remainingInHead;
      out.setRange(written, written + toCopy, head, _chunkOffset);
      written += toCopy;
      _chunkOffset += toCopy;
      _available -= toCopy;
      if (_chunkOffset == head.length) {
        _chunks.removeFirst();
        _chunkOffset = 0;
      }
    }
    return out;
  }

  Future<({int kind, Uint8List payload})> readFrame() async {
    await _ensure(wasmFrameHeaderSize);
    final header = _take(wasmFrameHeaderSize);
    final (:length, :kind) = readWasmFrameHeader(ByteData.sublistView(header));
    if (length > wasmMaxFrame) {
      throw const FormatException('Wasm host frame exceeds limit');
    }
    await _ensure(length);
    final payload = length == 0 ? Uint8List(0) : _take(length);
    return (kind: kind, payload: payload);
  }

  Future<void> cancel() => _sub.cancel();
}
