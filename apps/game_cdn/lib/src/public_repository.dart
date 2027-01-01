import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:devolve_core/devolve_core.dart'
    show publicDidDocumentUri, publicPdsFromDocument;
import 'package:web/web.dart' as web;

import 'devolve_hosting.dart';

Future<Uint8List> publicBytes(
  web.ReadableStream? stream,
  web.Headers headers,
  int limit,
) {
  if ((int.tryParse(headers.get('content-length') ?? '') ?? 0) > limit) {
    throw const BodyTooLarge();
  }
  return readBody(stream, limit);
}

Future<web.Response> fetchWithoutRedirects(
  Uri url,
  web.RequestInit options, [
  JSFunction? transport,
]) async {
  final config = _assign(JSObject(), options) as web.RequestInit;
  config.redirect = 'manual';
  final response = await fetchUsing(url, config, transport);
  if (response.status >= 300 && response.status < 400) {
    await response.body?.cancel().toDart;
    throw StateError('Unexpected upstream redirect.');
  }
  return response;
}

@JS('Object.assign')
external JSObject _assign(JSObject target, JSObject source);

final _identityCache =
    <String, ({String pds, List<String> alsoKnownAs, int expiresAt})>{};
const _identityCacheTtlMs = 60 * 1000;
const _identityCacheMax = 512;

Future<({String pds, List<String> alsoKnownAs})> publisherIdentity(
  String did, [
  JSFunction? transport,
]) async {
  final target = publicDidDocumentUri(did);
  final now = DateTime.now().millisecondsSinceEpoch;
  final cached = _identityCache[did];
  if (cached != null && cached.expiresAt > now) {
    return (pds: cached.pds, alsoKnownAs: cached.alsoKnownAs);
  }
  final options = web.RequestInit(signal: web.AbortSignal.timeout(8000));
  final reply = await fetchWithoutRedirects(target, options, transport);
  if (!reply.ok) throw StateError('Publisher identity unavailable.');
  final doc = hostObject(
    jsonDecode(
      utf8.decode(await publicBytes(reply.body, reply.headers, 65536)),
    ),
  );
  final url = publicPdsFromDocument(did, doc);
  final aka = <String>[
    for (final entry
        in doc?['alsoKnownAs'] is List ? doc!['alsoKnownAs'] as List : const [])
      if (entry is String) entry,
  ];
  if (_identityCache.length >= _identityCacheMax) {
    _identityCache.remove(_identityCache.keys.first);
  }
  _identityCache[did] = (
    pds: url.origin,
    alsoKnownAs: aka,
    expiresAt: now + _identityCacheTtlMs,
  );
  return (pds: url.origin, alsoKnownAs: aka);
}

Future<String> publisherPds(String did, [JSFunction? transport]) async =>
    (await publisherIdentity(did, transport)).pds;
