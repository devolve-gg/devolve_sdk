import 'dart:async';
import 'dart:typed_data';
import 'connection.dart';

/// An in-memory transport pair for in-process hosting and tests: what one
/// side sends, the other receives as an independent byte buffer.
final class MemoryTransportPair {
  MemoryTransportPair._(this.a, this.b);
  factory MemoryTransportPair() {
    final a = MemoryTransport._(), b = MemoryTransport._();
    a._peer = b;
    b._peer = a;
    return MemoryTransportPair._(a, b);
  }

  final MemoryTransport a, b;
}

class MemoryTransport implements GameConnection {
  MemoryTransport._();
  MemoryTransport? _peer;
  final _frames = StreamController<Uint8List>();
  bool _closed = false;
  int? _closeCode;
  String? _closeReason;

  @override
  Stream<Uint8List> get messages => _frames.stream;

  @override
  bool get open => !_closed && !_frames.isClosed;

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  @override
  void send(Uint8List bytes) {
    if (_closed) return;
    final peer = _peer;
    if (peer == null || peer._closed) return;
    peer._frames.add(Uint8List.fromList(bytes));
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (_closed) return;
    _closed = true;
    _closeCode = code;
    _closeReason = reason;
    unawaited(_frames.close());
    final peer = _peer;
    if (peer != null && !peer._closed) {
      peer._closed = true;
      peer._closeCode = code;
      peer._closeReason = reason;
      unawaited(peer._frames.close());
    }
    await Future<void>.delayed(Duration.zero);
  }
}
