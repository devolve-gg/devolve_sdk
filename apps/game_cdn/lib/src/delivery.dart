import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'devolve_hosting.dart';

/// Only single byte ranges are supported. Ignore malformed or multipart
/// requests. An empty interval represents a valid but unsatisfiable range.
typedef ByteRange = ({int start, int end});

ByteRange? requestedRange(web.Request request, int size) {
  if (request.method != 'GET' || request.headers.has('If-Range')) return null;
  final value = request.headers.get('Range');
  if (value == null) return null;
  final match = RegExp(
    r'^bytes=(\d*)-(\d*)$',
    caseSensitive: false,
  ).firstMatch(value.trim());
  if (match == null) return null;
  final first = int.tryParse(match[1]!);
  final last = int.tryParse(match[2]!);
  if (match[1]!.isEmpty) {
    if (last == null) return null;
    return (start: max(0, size - last), end: size);
  }
  if (first == null || last != null && last < first) return null;
  return (
    start: min(first, size),
    end: last == null ? size : min(size, last + 1),
  );
}

/// A verified stream from an edge store may lack random access. Discard
/// preceding chunks without buffering them and cancel once the range ends.
web.ReadableStream sliceBody(web.ReadableStream body, ByteRange range) {
  final reader = body.getReader() as web.ReadableStreamDefaultReader;
  var offset = 0;
  var done = false;
  JSPromise<JSAny?> cancel() => hostPromise<JSAny?>(() async {
    done = true;
    await reader.cancel().toDart;
    return null;
  });
  JSPromise<JSAny?> pull(web.ReadableStreamDefaultController controller) =>
      hostPromise<JSAny?>(() async {
        while (!done) {
          final result = await reader.read().toDart;
          if (done) return null;
          if (result.done) throw StateError('Incomplete verified blob.');
          final chunk = (result.value as JSUint8Array).toDart;
          final base = offset;
          offset += chunk.length;
          if (offset <= range.start) continue;
          controller.enqueue(
            Uint8List.sublistView(
              chunk,
              max(0, range.start - base),
              min(chunk.length, range.end - base),
            ).toJS,
          );
          if (offset >= range.end) {
            controller.close();
            await cancel().toDart;
          }
          break;
        }
        return null;
      });
  return web.ReadableStream(
    JSObject()
      ..['pull'] = pull.toJS
      ..['cancel'] = cancel.toJS,
  );
}

/// Prefer Brotli on equal quality. Never serve a coding with q=0.
String? contentCoding(String? value) {
  if (value == null) return null;
  final qualities = <String, double>{};
  for (final item in value.toLowerCase().split(',')) {
    final parts = item.trim().split(';');
    final name = parts.first.trim();
    final q = parts.length == 1
        ? 1.0
        : double.tryParse(
                parts.last.trim().replaceFirst(RegExp(r'^q\s*=\s*'), ''),
              ) ??
              0.0;
    qualities[name] = q >= 0 && q <= 1 ? q : 0;
  }
  final br = qualities['br'] ?? qualities['*'] ?? 0;
  final gzip = qualities['gzip'] ?? qualities['*'] ?? 0;
  if (max(br, gzip) <= 0 || max(br, gzip) < (qualities['identity'] ?? 0))
    return null;
  return br >= gzip ? 'br' : 'gzip';
}
