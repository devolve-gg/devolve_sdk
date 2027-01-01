library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

typedef HostJson = Map<String, Object?>;

/// Parse a service origin before building requests or advertising it to clients.
Uri? httpsOrigin(String? input, {bool allowPath = false}) {
  final url = input == null ? null : Uri.tryParse(input);
  if (url == null ||
      !url.isScheme('https') ||
      url.host.isEmpty ||
      url.userInfo.isNotEmpty ||
      url.port < 1 ||
      url.port > 65535 ||
      url.hasQuery ||
      url.hasFragment ||
      (!allowPath && url.path.isNotEmpty && url.path != '/') ||
      !RegExp(
        r'^(?:[a-zA-Z0-9.-]+|\[[a-fA-F0-9:.]+\])(?::\d+)?$',
      ).hasMatch(url.authority)) {
    return null;
  }
  return url;
}

/// Present exported handlers as native promises with native Error rejections.
JSPromise<T> hostPromise<T extends JSAny?>(Future<T> Function() action) =>
    _HostPromise(
          ((JSFunction resolve, JSFunction reject) {
            unawaited(() async {
              try {
                resolve.callAsFunction(null, await action());
              } catch (error) {
                reject.callAsFunction(null, _HostError(error.toString()));
              }
            }());
          }).toJS,
        )
        as JSPromise<T>;

@JS('Promise')
extension type _HostPromise._(JSObject _) implements JSObject {
  external factory _HostPromise(JSFunction callback);
}

@JS('Error')
extension type _HostError._(JSObject _) implements JSObject {
  external factory _HostError(String message);
}

@JS('fetch')
external JSPromise<web.Response> _hostFetch(
  web.URL url, [
  web.RequestInit? options,
]);

JSPromise<web.Response> hostFetch(String url, [web.RequestInit? options]) =>
    _hostFetch(web.URL(url), options);

@JS('JSON.stringify')
external String? stringify(JSAny? value);

HostJson? hostObject(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : null;

HostJson? jsObject(JSAny? value) {
  if (value.isUndefinedOrNull) return null;
  return hostObject(jsonDecode(stringify(value)!));
}

extension type HostEnv(JSObject value) implements JSObject {
  JSAny? lookup(String name) => value.getProperty<JSAny?>(name.toJS);
  String? text(String name) {
    final raw = lookup(name);
    return raw.isA<JSString>() ? (raw as JSString).toDart : null;
  }

  T? binding<T extends JSAny>(String name) => lookup(name) as T?;
}

Future<web.Response> fetchUsing(
  Uri url,
  web.RequestInit options,
  JSFunction? transport,
) {
  if (transport == null) return hostFetch(url.toString(), options).toDart;
  return (transport.callAsFunction(null, web.URL(url.toString()), options)
          as JSPromise<web.Response>)
      .toDart;
}

web.Response jsonResponse(
  Object? value,
  int status, [
  Map<String, String> headers = const {},
]) => web.Response(
  jsonEncode(value).toJS,
  responseOptions(status, {'Content-Type': 'application/json', ...headers}),
);

web.ResponseInit responseOptions(int status, Map<String, String> headers) =>
    web.ResponseInit(
      status: status,
      headers: headers.jsify() as web.HeadersInit,
    );

Future<Uint8List> readBody(web.ReadableStream? stream, int max) async {
  if (stream == null) return Uint8List(0);
  final reader = stream.getReader() as web.ReadableStreamDefaultReader;
  final bytes = BytesBuilder(copy: false);
  try {
    while (true) {
      final chunk = await reader.read().toDart;
      if (chunk.done) return bytes.takeBytes();
      final data = (chunk.value as JSUint8Array).toDart;
      if (bytes.length + data.length > max) {
        await reader.cancel().toDart;
        throw const BodyTooLarge();
      }
      bytes.add(data);
    }
  } finally {
    reader.releaseLock();
  }
}

class BodyTooLarge implements Exception {
  const BodyTooLarge();
}
