import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:crypto/crypto.dart';
import 'package:devolve_publishing/devolve_publishing.dart'
    show fileCidFromDigest;
import 'package:web/web.dart' as web;

import 'devolve_hosting.dart';
import 'release_cache.dart';

@JS('crypto.randomUUID')
external String _randomId();

@JS('crypto.DigestStream')
extension type _DigestStream._(JSObject _) implements web.WritableStream {
  external factory _DigestStream(String algorithm);
  external JSPromise<JSArrayBuffer> get digest;
}

// Use native streaming SHA-256 where available, with an incremental Dart
// fallback for Fetch runtimes that only implement standard Web Crypto.
class _BlobHash implements Sink<Digest> {
  final _native =
      (globalContext['crypto'] as JSObject?)?['DigestStream'] != null
      ? _DigestStream('SHA-256')
      : null;
  late final _writer = _native?.getWriter();
  late final _dart = sha256.startChunkedConversion(this);
  late String _cid;

  @override
  void add(Digest data) => _cid = fileCidFromDigest(data.bytes);

  @override
  void close() {}

  Future<void> update(JSUint8Array bytes) async {
    final writer = _writer;
    if (writer == null) {
      _dart.add(bytes.toDart);
    } else {
      await writer.write(bytes).toDart;
    }
  }

  Future<String> finish() async {
    final writer = _writer;
    if (writer == null) {
      _dart.close();
      return _cid;
    }
    await writer.close().toDart;
    return fileCidFromDigest(
      (await _native!.digest.toDart).toDart.asUint8List(),
    );
  }
}

// A Worker can discard a request without running its finally blocks. Keep
// only plain values here. Waiting on another request's Future can hang when
// its owner disconnects. A live request renews its place in the queue.
class _Reader<T extends Object> {
  _Reader(this.key);
  final String key;
  DateTime renewed = DateTime.now();
  T? object;
  int? error;

  void renew() => renewed = DateTime.now();
}

class EdgeDownloads {
  final _large = _Downloads<String>();
  final _small = _Downloads<Uint8List>();
  late final _fallback = _EdgeReleaseCache(this);

  ReleaseCache cacheFor(HostEnv env) {
    final caches = globalContext['caches'] as JSObject?;
    final cache =
        env.binding<web.Cache>('GAME_BLOB_CACHE') ??
        caches?['default'] as web.Cache?;
    return cache == null ? _fallback : _EdgeReleaseCache(this, edge: cache);
  }
}

class _Downloads<T extends Object> {
  static const _maxDownloads = 4;
  static const _maxQueued = 32;
  static const _maxReaders = 64;
  final _readers = <_Reader<T>>[];
  void _expire() {
    final cutoff = DateTime.now().subtract(const Duration(seconds: 5));
    _readers.removeWhere((r) => r.renewed.isBefore(cutoff));
  }

  Future<T> share(String key, Future<T> Function() download) async {
    _expire();
    final keys = _readers.map((r) => r.key).toSet();
    if (_readers.length >= _maxReaders ||
        (keys.length >= _maxDownloads + _maxQueued && !keys.contains(key))) {
      throw const BlobUnavailable(503);
    }
    final reader = _Reader<T>(key);
    _readers.add(reader);
    var delay = 10;
    // The first reader of each of the first four distinct keys owns the
    // download. Each waiter uses its own timer and can replace a lost owner.
    while (_readers.contains(reader)) {
      final first = _readers.firstWhere((r) => r.key == key);
      if (first == reader &&
          _readers
              .map((r) => r.key)
              .toSet()
              .take(_maxDownloads)
              .contains(key)) {
        return _run(reader, download);
      }
      await Future<void>.delayed(Duration(milliseconds: delay));
      if (delay < 160) delay *= 2;
      reader.renew();
      _expire();
    }
    return reader.object ?? (throw BlobUnavailable(reader.error ?? 503));
  }

  Future<T> _run(_Reader<T> owner, Future<T> Function() download) async {
    final heartbeat = Timer.periodic(
      const Duration(seconds: 1),
      (_) => owner.renew(),
    );
    try {
      final object = await download();
      owner.object = object;
      return object;
    } catch (error) {
      owner.error = error is BlobUnavailable ? error.status : 502;
      rethrow;
    } finally {
      heartbeat.cancel();
      if (_readers.contains(owner)) {
        _readers.removeWhere((reader) {
          if (reader.key != owner.key) return false;
          reader.object = owner.object;
          reader.error = owner.error;
          return true;
        });
      }
    }
  }
}

class _EdgeReleaseCache extends ReleaseCache {
  _EdgeReleaseCache(this.downloads, {super.edge});
  final EdgeDownloads downloads;
  static const _ttl = Duration(days: 1);
  static final _id = RegExp(r'^[0-9a-f-]{36}$');

  @override
  Future<web.ReadableStream?> loadBlob(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
  ) async {
    // Plain verified bytes are safe to share even if a cache write fails.
    // Each reader gets a new stream owned by its own request.
    final bytes = await downloads._small.share(
      '$key/$size',
      () => loadBytes(key, cid, size, fetch),
    );
    return web.Response(bytes.toJS).body;
  }

  @override
  Future<web.ReadableStream?> blob(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
  ) async {
    if (size <= 1024 * 1024) {
      return super.blob(key, cid, size, fetch);
    }
    // A memory-only runtime cannot safely stage a large release.
    if (edge == null) throw const BlobUnavailable(503);
    final index = '$key/verified/$size';
    final cached = await _lookup(index, size);
    if (cached != null) return cached;

    final object = await downloads._large.share(index, () async {
      final id = _randomId();
      final object = '$index/$id';
      await _stage(object, cid, size, fetch);
      // The index is the only way to discover a staged object. No failed
      // or partial download can replace a verified file.
      await put(index, ascii.encode(id), _ttl);
      return object;
    });
    // Cache writes are best effort. Every caller opens its own body and
    // fails closed if the host declined or evicted the object.
    final body = await _open(object, size);
    if (body == null) throw const BlobUnavailable(503);
    return body;
  }

  Future<web.ReadableStream?> _lookup(String index, int size) async {
    final marker = await get(index);
    if (marker == null) return null;
    try {
      final id = ascii.decode(await readBody(marker.body, 36));
      if (_id.hasMatch(id)) return await _open('$index/$id', size);
    } catch (_) {
      // An unreadable index is a miss. Fetch and verify a fresh copy.
    }
    return null;
  }

  Future<web.ReadableStream?> _open(String object, int size) async {
    final response = await get(object);
    if (response == null) return null;
    final length = response.headers.get('Content-Length');
    if (response.status == 200 && (length == null || length == '$size')) {
      return response.body;
    }
    await response.body?.cancel().toDart;
    return null;
  }

  Future<void> _stage(
    String object,
    String cid,
    int size,
    FetchBlob fetch,
  ) async {
    final body = await upstream(size, fetch);
    if (body == null) throw const BlobUnavailable(502);
    final reader = body.getReader() as web.ReadableStreamDefaultReader;
    final hash = _BlobHash();
    var received = 0;
    var complete = false;
    var failed = false;

    // Let the backing store pull one chunk at a time. A cloned response or
    // a tee would buffer the entire slower branch while verification runs.
    JSPromise<JSAny?> pull(web.ReadableStreamDefaultController controller) =>
        hostPromise<JSAny?>(() async {
          try {
            final chunk = await reader.read().toDart;
            if (chunk.done) {
              complete = true;
              controller.close();
            } else {
              final bytes = chunk.value as JSUint8Array;
              received += bytes.toDart.length;
              if (received > size) throw const BlobUnavailable(502);
              await hash.update(bytes);
              controller.enqueue(bytes);
            }
          } catch (_) {
            failed = true;
            rethrow;
          }
          return null;
        });

    final stream = web.ReadableStream(JSObject()..['pull'] = pull.toJS);
    final response = web.Response(
      stream,
      responseOptions(200, {
        'Cache-Control': 'public, max-age=${_ttl.inSeconds}',
        'Content-Type': 'application/octet-stream',
      }),
    );
    var verified = false;
    try {
      await edge!.put(object.toJS, response).toDart;
      if (!complete) throw BlobUnavailable(failed ? 502 : 503);
      final actual = await hash.finish();
      if (received != size || actual != cid) {
        throw const BlobUnavailable(502);
      }
      verified = true;
    } on BlobUnavailable {
      rethrow;
    } catch (_) {
      throw BlobUnavailable(failed ? 502 : 503);
    } finally {
      if (!complete) {
        try {
          await reader.cancel().toDart;
        } catch (_) {
          // A failed stream can already be errored when storage stops reading.
        }
      }
      reader.releaseLock();
      if (!verified) {
        try {
          await edge!.delete(object.toJS).toDart;
        } catch (_) {
          // Unindexed entries are unreachable and expire automatically.
        }
      }
    }
  }
}
