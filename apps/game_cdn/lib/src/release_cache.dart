import 'dart:js_interop';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart' show fileCid;
import 'package:web/web.dart' as web;

import 'devolve_hosting.dart';
import 'delivery.dart';

typedef FetchBlob = Future<web.Response> Function();

class BlobUnavailable implements Exception {
  const BlobUnavailable(this.status);
  final int status;
}

/// Stores only records and bytes the gateway has already verified. Keys
/// belong to an internal URL namespace that the gateway never serves.
class ReleaseCache {
  ReleaseCache({this.edge});

  final web.Cache? edge;
  final _memory = <String, ({Uint8List bytes, DateTime expires})>{};
  static const _budget = 16 * 1024 * 1024;
  int _used = 0;

  Future<web.ReadableStream?> rangeBlob(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
    ByteRange range,
  ) async => sliceBody((await blob(key, cid, size, fetch))!, range);

  Future<web.ReadableStream?> blob(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
  ) async {
    final cached = await get(key);
    if (cached != null) {
      if (cached.headers.get('Content-Length') == '$size') return cached.body;
      await cached.body?.cancel().toDart;
    }
    return loadBlob(key, cid, size, fetch);
  }

  Future<web.ReadableStream?> loadBlob(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
  ) async {
    final bytes = await loadBytes(key, cid, size, fetch);
    return web.Response(bytes.toJS).body;
  }

  Future<web.ReadableStream?> upstream(int size, FetchBlob fetch) async {
    final response = await fetch();
    final length = int.tryParse(response.headers.get('Content-Length') ?? '');
    if (!response.ok || (length != null && length > size)) {
      await response.body?.cancel().toDart;
      throw BlobUnavailable(response.status == 404 ? 404 : 502);
    }
    return response.body;
  }

  Future<Uint8List> loadBytes(
    String key,
    String cid,
    int size,
    FetchBlob fetch,
  ) async {
    final bytes = await readBody(await upstream(size, fetch), size);
    if (bytes.length != size || fileCid(bytes) != cid) {
      throw const BlobUnavailable(502);
    }
    await put(key, bytes, const Duration(days: 365));
    return bytes;
  }

  Future<web.Response?> get(String key) async {
    final cache = edge;
    if (cache != null) {
      try {
        return await cache.match(key.toJS).toDart;
      } catch (_) {
        return null;
      }
    }
    final entry = _memory.remove(key);
    if (entry == null) return null;
    if (!DateTime.now().isBefore(entry.expires)) {
      _used -= entry.bytes.length;
      return null;
    }
    _memory[key] = entry;
    return web.Response(
      entry.bytes.toJS,
      responseOptions(200, {'Content-Length': '${entry.bytes.length}'}),
    );
  }

  Future<void> put(String key, Uint8List bytes, Duration ttl) async {
    final cache = edge;
    if (cache != null) {
      try {
        await cache
            .put(
              key.toJS,
              web.Response(
                bytes.toJS,
                responseOptions(200, {
                  'Content-Length': '${bytes.length}',
                  'Cache-Control': 'public, max-age=${ttl.inSeconds}',
                }),
              ),
            )
            .toDart;
      } catch (_) {
        // Storage is best effort. The verified origin response still serves.
      }
      return;
    }
    if (bytes.length > _budget) return;
    _used -= _memory.remove(key)?.bytes.length ?? 0;
    while (_used + bytes.length > _budget || _memory.length >= 2048) {
      _used -= _memory.remove(_memory.keys.first)!.bytes.length;
    }
    _memory[key] = (bytes: bytes, expires: DateTime.now().add(ttl));
    _used += bytes.length;
  }
}
