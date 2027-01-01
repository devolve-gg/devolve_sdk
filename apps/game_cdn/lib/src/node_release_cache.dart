import 'dart:async';
import 'dart:collection';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart'
    show fileCidFromDigest;
import 'package:web/web.dart' as web;

import 'devolve_hosting.dart';
import 'delivery.dart';
import 'node_host.dart';
import 'release_cache.dart';

extension type NodeBlobIO(JSObject _) implements JSObject {
  external String tmpdir();
  external String randomUUID();
  external JSPromise<_File> open(String path, String flags, int mode);
  external JSPromise<JSAny?> unlink(String path);
  external _Hash createHash(String algorithm);
}

extension type _Hash(JSObject _) implements JSObject {
  external void update(JSUint8Array chunk);
  external JSUint8Array digest();
}

extension type _File(JSObject _) implements JSObject {
  external JSPromise<JSAny?> writeFile(JSUint8Array data);
  external JSPromise<_Read> read(
    JSUint8Array data,
    int offset,
    int length,
    int position,
  );
  external JSPromise<JSAny?> close();
}

extension type _Read(JSObject _) implements JSObject {
  external int get bytesRead;
}

typedef _OpenBody = web.ReadableStream? Function(ByteRange?);
typedef _Key = (String, int);

/// One cache per Node server. Only share the result of verification, never
/// a response stream or the first caller's headers.
class NodeReleaseCache extends ReleaseCache {
  NodeReleaseCache(this.node, this.io);

  final NodeHost node;
  final NodeBlobIO io;
  static const _memoryFileLimit = 1024 * 1024;
  static const _diskBudget = 1024 * 1024 * 1024;
  static const _maxFiles = 64;
  static const _maxDownloads = 4;
  static const _maxQueued = 32;

  final _pending = <_Key, Future<_OpenBody>>{};
  final _queue = Queue<Completer<void>>();
  final _disk = <_Key, _DiskBlob>{};
  int _active = 0;
  int _reservedBytes = 0;
  int _reservedFiles = 0;
  bool _closed = false;

  @override
  Future<web.ReadableStream?> loadBlob(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
  ) => _open(key, cid, size, fetch, null);

  @override
  Future<web.ReadableStream?> rangeBlob(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
    ByteRange range,
  ) => size <= _memoryFileLimit
      ? super.rangeBlob(key, cid, size, fetch, range)
      : _open(key, cid, size, fetch, range);

  Future<web.ReadableStream?> _open(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
    ByteRange? range,
  ) async {
    final id = (key, size);
    final hit = _disk.remove(id);
    if (hit != null) {
      _disk[id] = hit;
      return hit.open(range);
    }
    final loading = _pending.putIfAbsent(id, () => _load(id, cid, fetch));
    try {
      final open = await loading;
      return open(range);
    } finally {
      if (identical(_pending[id], loading)) _pending.remove(id);
    }
  }

  Future<_OpenBody> _load(_Key id, String cid, FetchBlob fetch) async {
    if (_active == _maxDownloads) {
      if (_queue.length >= _maxQueued) throw const BlobUnavailable(503);
      final ready = Completer<void>();
      _queue.add(ready);
      await ready.future;
    } else {
      _active++;
    }
    try {
      if (_closed) throw const BlobUnavailable(503);
      final (key, size) = id;
      if (size <= _memoryFileLimit) {
        final bytes = await loadBytes(key, cid, size, fetch);
        return (_) => web.Response(bytes.toJS).body;
      }
      // Reserve space for incomplete downloads too. An active reader pins
      // its file until it finishes or cancels its own stream.
      while (_reservedBytes + size > _diskBudget ||
          _reservedFiles >= _maxFiles) {
        final oldest = _disk.entries
            .where((e) => e.value.readers == 0 && !_pending.containsKey(e.key))
            .firstOrNull;
        if (oldest == null) throw const BlobUnavailable(503);
        final entry = _disk.remove(oldest.key)!;
        _release(entry.size);
        await entry.file.close().toDart;
      }
      _reservedBytes += size;
      _reservedFiles++;
      try {
        final entry = await _download(cid, size, fetch);
        if (_closed) {
          await entry.file.close().toDart;
          throw const BlobUnavailable(503);
        }
        _disk[id] = entry;
        return entry.open;
      } catch (_) {
        _release(size);
        rethrow;
      }
    } finally {
      if (_queue.isEmpty) {
        _active--;
      } else {
        _queue.removeFirst().complete();
      }
    }
  }

  void _release(int size) {
    _reservedBytes -= size;
    _reservedFiles--;
  }

  Future<_DiskBlob> _download(String cid, int size, FetchBlob fetch) async {
    // Exclusive, owner-only and unlinked before writing. Closing the handle
    // (including on process exit) frees the file without a cleanup job.
    final path = node.resolve(io.tmpdir(), 'devolve-${io.randomUUID()}');
    const ownerReadWrite = 0x180; // Unix mode 0600.
    final file = await io.open(path, 'wx+', ownerReadWrite).toDart;
    try {
      await io.unlink(path).toDart;
      final body = await upstream(size, fetch);
      if (body == null) throw const BlobUnavailable(502);
      final reader = body.getReader() as web.ReadableStreamDefaultReader;
      final hash = io.createHash('sha256');
      var received = 0;
      try {
        while (true) {
          final chunk = await reader.read().toDart;
          if (chunk.done) break;
          final bytes = chunk.value as JSUint8Array;
          received += bytes.toDart.length;
          if (received > size) throw const BlobUnavailable(502);
          hash.update(bytes);
          await file.writeFile(bytes).toDart;
        }
      } catch (_) {
        await reader.cancel().toDart;
        rethrow;
      } finally {
        reader.releaseLock();
      }
      if (received != size || fileCidFromDigest(hash.digest().toDart) != cid) {
        throw const BlobUnavailable(502);
      }
      return _DiskBlob(file, size);
    } catch (_) {
      await file.close().toDart;
      rethrow;
    }
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait([
      for (final entry in _disk.values) entry.file.close().toDart,
    ]);
    _disk.clear();
  }
}

class _DiskBlob {
  _DiskBlob(this.file, this.size);
  final _File file;
  final int size;
  int readers = 0;

  // Positional reads give every client its own cursor and backpressure.
  web.ReadableStream open(ByteRange? range) {
    readers++;
    var offset = range?.start ?? 0;
    final end = range?.end ?? size;
    var done = false;
    void release() {
      if (!done) readers--;
      done = true;
    }

    JSPromise<JSAny?> pull(web.ReadableStreamDefaultController controller) =>
        hostPromise<JSAny?>(() async {
          try {
            final length = min(64 * 1024, end - offset);
            final buffer = Uint8List(length);
            final result = await file
                .read(buffer.toJS, 0, length, offset)
                .toDart;
            if (done) return null;
            if (result.bytesRead == 0) {
              throw StateError('Incomplete cached file.');
            }
            offset += result.bytesRead;
            controller.enqueue(
              Uint8List.sublistView(buffer, 0, result.bytesRead).toJS,
            );
            if (offset == end) {
              controller.close();
              release();
            }
          } catch (_) {
            release();
            rethrow;
          }
          return null;
        });

    return web.ReadableStream(
      JSObject()
        ..['cancel'] = ((JSAny? _) => release()).toJS
        ..['pull'] = pull.toJS,
    );
  }
}
