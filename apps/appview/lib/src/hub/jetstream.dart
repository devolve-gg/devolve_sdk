/// Filtered AT Protocol Jetstream consumer for indexing catalog, world, and
/// activity records published on external PDSes (e.g. Bluesky accounts).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:atproto_oauth_client/http_utils.dart' show readBoundedStream;
import 'package:devolve_oauth/devolve_oauth.dart' show SafeHttpClient;
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:devolve_worlds/devolve_worlds.dart';
import 'package:devolve_worlds/pds.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'firehose.dart';

/// Resolved AT Protocol DID document fields needed by the hub and announcer.
final class ResolvedDidIdentity {
  const ResolvedDidIdentity({
    required this.did,
    required this.handle,
    required this.pdsOrigin,
    required this.fetchedAt,
  });

  final String did;
  final String handle;
  final String? pdsOrigin;
  final DateTime fetchedAt;
}

class _IdentityLookup {
  int readers = 0;
}

/// Bounded, cached DID → `(handle, pdsOrigin)` resolver (`did:plc` + `did:web`).
final class DidIdentityResolver {
  DidIdentityResolver({
    this.plcDirectoryUrl = 'https://plc.directory',
    this.entryway,
    this.allowPrivateNetwork = false,
    this.cacheTtl = const Duration(minutes: 10),
    this.maxEntries = 1024,
    http.Client? httpClient,
    DateTime Function()? now,
  }) : _ownsClient = httpClient == null,
       _client =
           httpClient ?? (allowPrivateNetwork ? IOClient() : SafeHttpClient()),
       _now = now ?? DateTime.now;

  final String plcDirectoryUrl;
  final Uri? entryway;
  final bool allowPrivateNetwork;
  final Duration cacheTtl;
  final int maxEntries;
  final http.Client _client;
  final bool _ownsClient;
  final DateTime Function() _now;

  final _cache = <String, ResolvedDidIdentity>{};

  final _handles = <String, ResolvedDidIdentity>{};
  static final _handle = RegExp(
    r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );

  // An identity notification also invalidates lookups already in flight.
  final _pending = <String, _IdentityLookup>{};

  void _finish(String key, _IdentityLookup lookup) {
    lookup.readers--;
    if (lookup.readers == 0 && identical(lookup, _pending[key])) {
      _pending.remove(key);
    }
  }

  void invalidate(String did, String? handle) {
    final previous = _cache.remove(did)?.handle;
    _pending.remove(did);
    for (final alias in [previous, handle?.toLowerCase()].nonNulls) {
      _handles.remove(alias);
      _pending.remove(alias);
    }
    _handles.removeWhere((_, identity) => identity.did == did);
  }

  /// Null means discovery failed. An empty string means no verified alias.
  Future<String?> canonicalHandle(String did) async {
    final identity = await resolve(did);
    if (identity == null) return null;
    final handle = identity.handle;
    if (handle.isEmpty || handle == 'handle.invalid') return '';
    return await resolveHandle(handle) == did ? handle : '';
  }

  /// Only cache aliases confirmed in both directions. A DID's alsoKnownAs
  /// alone cannot claim another publisher's handle.
  Future<String?> resolveHandle(String handle) async {
    final origin = entryway;
    if (origin == null || handle.length > 253 || !_handle.hasMatch(handle)) {
      return null;
    }
    final cached = _handles[handle];
    if (cached != null &&
        _now().toUtc().difference(cached.fetchedAt) < cacheTtl) {
      return cached.did;
    }
    final lookup = _pending[handle] ??= _IdentityLookup();
    lookup.readers++;
    try {
      final row = await _json(
        origin
            .resolve('/xrpc/com.atproto.identity.resolveHandle')
            .replace(queryParameters: {'handle': handle}),
      );
      final did = row?['did'];
      if (did is! String) return null;
      final identity = await resolve(did);
      if (identity == null ||
          identity.handle != handle ||
          !identical(_pending[handle], lookup) ||
          !identical(_cache[did], identity)) {
        return null;
      }
      if (_handles.length >= maxEntries) _handles.remove(_handles.keys.first);
      _handles[handle] = identity;
      return did;
    } catch (_) {
      return null;
    } finally {
      _finish(handle, lookup);
    }
  }

  Future<Map?> _json(Uri uri) async {
    final req = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['Accept'] = 'application/json';
    final res = await _client.send(req).timeout(const Duration(seconds: 5));
    final bytes = await readBoundedStream(
      res.stream,
      maxBytes: 128 * 1024,
      timeout: const Duration(seconds: 5),
    );
    if (res.statusCode != 200) return null;
    final json = jsonDecode(utf8.decode(bytes));
    return json is Map ? json : null;
  }

  Future<ResolvedDidIdentity?> resolve(String did) async {
    final now = _now().toUtc();
    final cached = _cache[did];
    if (cached != null && now.difference(cached.fetchedAt) < cacheTtl) {
      return cached;
    }

    Uri? docUri;
    if (RegExp(r'^did:plc:[a-z0-9]{24}$').hasMatch(did)) {
      final base = plcDirectoryUrl.replaceFirst(RegExp(r'/$'), '');
      docUri = Uri.tryParse('$base/$did');
    } else {
      docUri = webDidDocumentUri(did, allowPrivateNetwork: allowPrivateNetwork);
    }
    if (docUri == null) return null;
    final lookup = _pending[did] ??= _IdentityLookup();
    lookup.readers++;

    try {
      final parsed = await _json(docUri);
      if (!identical(_pending[did], lookup) ||
          parsed == null ||
          parsed['id'] != did) {
        return null;
      }

      var handle = '';
      final aka = parsed['alsoKnownAs'];
      if (aka is List) {
        for (final entry in aka) {
          if (entry is String && entry.startsWith('at://')) {
            final candidate = entry.substring('at://'.length).toLowerCase();
            if (candidate.length <= 253 && _handle.hasMatch(candidate)) {
              handle = candidate;
              break;
            }
          }
        }
      }

      final pdsOrigin = pdsOriginFromDocument(
        did,
        parsed,
        allowPrivateNetwork: allowPrivateNetwork,
      )?.origin;
      final identity = ResolvedDidIdentity(
        did: did,
        handle: handle,
        pdsOrigin: pdsOrigin,
        fetchedAt: now,
      );
      if (_cache.length >= maxEntries) {
        _cache.remove(_cache.keys.first);
      }
      _cache[did] = identity;
      return identity;
    } catch (_) {
      return null;
    } finally {
      _finish(did, lookup);
    }
  }

  void close() {
    if (_ownsClient) {
      _client.close();
    }
  }
}

/// Normalizes a Jetstream subscribe endpoint, adding Devolve's catalog/world
/// `wantedCollections` filters when none were specified.
Uri jetstreamEndpoint(Uri uri) {
  final scheme = uri.scheme == 'wss' || uri.scheme == 'https' ? 'wss' : 'ws';
  final path = uri.path.isEmpty || uri.path == '/' ? '/subscribe' : uri.path;
  final existing = Map<String, List<String>>.from(uri.queryParametersAll);
  if (!existing.containsKey('wantedCollections')) {
    existing['wantedCollections'] = const [
      catalogCollection,
      worldCollection,
      activityCollection,
    ];
  }
  final query = existing.entries
      .expand(
        (entry) => entry.value.map(
          (v) =>
              '${Uri.encodeQueryComponent(entry.key)}=${Uri.encodeQueryComponent(v)}',
        ),
      )
      .join('&');
  return Uri(
    scheme: scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: path,
    query: query.isEmpty ? null : query,
  );
}

/// Consumes JSON commit events from an AT Protocol Jetstream WebSocket and
/// forwards them to [FirehoseSink].
final class JetstreamConsumer {
  JetstreamConsumer({
    required Uri endpoint,
    required this.sink,
    required this.readCursor,
    required this.writeCursor,
    required this.resolver,
    this.onIdentity,
    this.fallbackSourceOrigin,
    this.initialRewind = const Duration(hours: 24),
    this.reconnectRewind = const Duration(seconds: 5),
    this.log,
    this.retryBase = const Duration(seconds: 1),
    this.retryMax = const Duration(seconds: 30),
    DateTime Function()? now,
  }) : endpoint = jetstreamEndpoint(endpoint),
       _now = now ?? DateTime.now;

  final Uri endpoint;
  final FirehoseSink sink;
  final int? Function() readCursor;
  final Future<void> Function(int timeUs) writeCursor;
  final DidIdentityResolver resolver;
  final void Function(String did, String? handle)? onIdentity;
  final String? fallbackSourceOrigin;
  final Duration initialRewind;
  final Duration reconnectRewind;
  final void Function(String message)? log;
  final Duration retryBase, retryMax;
  final DateTime Function() _now;

  static const int maxFrameBytes = 1024 * 1024;

  WebSocket? _socket;
  Timer? _retry;
  int _failures = 0;
  bool _stopped = true;
  int _epoch = 0;
  int _delivered = 0;
  Future<void> _serial = Future<void>.value();

  int get delivered => _delivered;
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
    await _serial.catchError((Object _) {});
  }

  Uri _connectUri() {
    final saved = readCursor();
    int? cursorUs;
    if (saved != null) {
      final rewindUs = reconnectRewind.inMicroseconds;
      cursorUs = saved > rewindUs ? saved - rewindUs : 0;
    } else if (initialRewind > Duration.zero) {
      cursorUs =
          _now().toUtc().microsecondsSinceEpoch - initialRewind.inMicroseconds;
      if (cursorUs < 0) cursorUs = 0;
    }

    if (cursorUs == null) return endpoint;
    final params = Map<String, List<String>>.from(endpoint.queryParametersAll);
    params['cursor'] = ['$cursorUs'];
    final query = params.entries
        .expand(
          (e) => e.value.map(
            (v) =>
                '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(v)}',
          ),
        )
        .join('&');
    return endpoint.replace(query: query);
  }

  Future<void> _connect(int epoch) async {
    final connectUrl = _connectUri();
    try {
      final socket = _socket = await connectBoundedWebSocket(
        connectUrl,
        maxMessageBytes: maxFrameBytes,
        headers: const {'User-Agent': 'devolve-hub/0.1'},
      ).timeout(const Duration(seconds: 20));
      socket.pingInterval = const Duration(seconds: 30);
      if (_stopped || epoch != _epoch) {
        await socket.close();
        return;
      }
      _failures = 0;
      log?.call('jetstream: connected to $connectUrl');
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

  void _onData(Object data, int epoch) {
    if (epoch != _epoch || _stopped) return;
    String rawText;
    if (data is String) {
      if (data.length > maxFrameBytes) return;
      rawText = data;
    } else if (data is List<int>) {
      if (data.length > maxFrameBytes) return;
      try {
        rawText = utf8.decode(data);
      } on FormatException {
        return;
      }
    } else {
      return;
    }

    _serial = _serial.then((_) async {
      if (_stopped || epoch != _epoch) return;
      await _handleJson(rawText);
    }).catchError((Object error) {
      log?.call('jetstream: frame not handled: $error');
    });
  }

  Future<void> _handleJson(String rawText) async {
    final Object? decoded;
    try {
      decoded = jsonDecode(rawText);
    } on FormatException {
      return;
    }
    if (decoded is! Map) return;
    final did = decoded['did'];
    final timeUs = decoded['time_us'];
    if (did is! String || !did.startsWith('did:') || timeUs is! int) return;

    if (decoded['kind'] == 'identity') {
      final identity = decoded['identity'];
      onIdentity?.call(
        did,
        identity is Map ? identity['handle'] as String? : null,
      );
      await writeCursor(timeUs);
      return;
    }
    if (decoded['kind'] != 'commit') {
      return;
    }
    final commitMap = decoded['commit'];
    if (commitMap is! Map) return;
    final operation = commitMap['operation'];
    final collection = commitMap['collection'];
    final rkey = commitMap['rkey'];
    if (operation is! String || collection is! String || rkey is! String) {
      return;
    }
    if (!const {'create', 'update', 'delete'}.contains(operation)) return;

    Map<String, dynamic>? record;
    String? cid;
    if (operation != 'delete') {
      final rawRecord = commitMap['record'];
      final rawCid = commitMap['cid'];
      if (rawRecord is Map) {
        record = Map<String, dynamic>.from(rawRecord);
      }
      if (rawCid is String && rawCid.isNotEmpty) {
        cid = rawCid;
      }
    }

    final identity = await resolver.resolve(did);
    final sourceOrigin = identity?.pdsOrigin ?? fallbackSourceOrigin;
    if (collection == catalogCollection &&
        operation != 'delete' &&
        identity != null) {
      await resolver.resolveHandle(identity.handle);
    }
    final commitTime = DateTime.fromMicrosecondsSinceEpoch(timeUs, isUtc: true);
    final commit = FirehoseCommit(
      seq: timeUs,
      repo: did,
      time: commitTime,
      sourceOrigin: sourceOrigin,
      ops: [
        FirehoseOp(
          action: operation,
          path: '$collection/$rkey',
          cid: cid,
          record: record,
        ),
      ],
    );

    _delivered++;
    try {
      await sink.onCommit(commit);
    } catch (error) {
      log?.call('jetstream: commit $timeUs not indexed: $error');
    }
    try {
      await writeCursor(timeUs);
    } catch (error) {
      log?.call('jetstream: cursor not saved: $error');
    }
  }

  void _drop(int epoch, String why) {
    if (epoch != _epoch || _stopped) return;
    _socket = null;
    _failures++;
    final delay = retryBase * pow(2, min(_failures, 10));
    final wait = delay > retryMax ? retryMax : delay;
    log?.call('jetstream: $why; reconnecting in ${wait.inSeconds}s');
    _retry?.cancel();
    _retry = Timer(wait, () => unawaited(_connect(++_epoch)));
  }
}
