import 'dart:async';
import 'dart:js_interop';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

@JS('fetch')
external JSPromise<web.Response> _fetch(JSString url, web.RequestInit init);

/// Same-origin PDSes must also receive anonymous requests without cookies.
http.Client publicReadClient() => _AnonymousClient();

final class _AnonymousClient extends http.BaseClient {
  final controller = web.AbortController();

  @override
  void close() => controller.abort();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request case http.Abortable(:final abortTrigger?)) {
      unawaited(abortTrigger.then((_) => controller.abort()));
    }
    try {
      final response = await _fetch(
        request.url.toString().toJS,
        web.RequestInit(
          method: 'GET',
          credentials: 'omit',
          redirect: 'error',
          signal: controller.signal,
        ),
      ).toDart;
      return http.StreamedResponse(
        _body(response, request.url),
        response.status,
      );
    } catch (e) {
      if (controller.signal.aborted) {
        throw http.RequestAbortedException(request.url);
      }
      throw http.ClientException(e.toString(), request.url);
    }
  }

  Stream<List<int>> _body(web.Response response, Uri uri) async* {
    final reader =
        response.body?.getReader() as web.ReadableStreamDefaultReader?;
    if (reader == null) return;
    try {
      while (true) {
        final chunk = await reader.read().toDart;
        if (chunk.done) return;
        yield (chunk.value! as JSUint8Array).toDart;
      }
    } catch (e) {
      if (controller.signal.aborted) throw http.RequestAbortedException(uri);
      throw http.ClientException(e.toString(), uri);
    } finally {
      controller.abort();
      reader.releaseLock();
    }
  }
}
