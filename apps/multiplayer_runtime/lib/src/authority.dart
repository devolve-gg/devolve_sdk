import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart' show hashJson;

import 'common.dart';
export 'package:devolve_publishing/authority_records.dart'
    show approvedCollection;

class RpcError implements Exception {
  RpcError(this.status, this.payload);
  final int status;
  final Json payload;
  Object? get code => payload['error'];
}

/// The authority service provisions game accounts and commits all writes.
/// The runtime caches only the public repository location for each game.
class Authorities {
  Authorities({
    String? nodeOrigin,
    String? internalToken,
    this.allowPrivateNetwork = false,
    HttpClient? client,
  }) : _nodeOriginRaw = nodeOrigin?.trim(),
       _internalToken = internalToken?.trim(),
       _client = client ?? HttpClient(),
       _ownsClient = client == null;

  final String? _nodeOriginRaw;
  final String? _internalToken;
  final bool allowPrivateNetwork;

  Future<Json> workerHttp(String scope, Json rule, String? body) => _post(
    '/internal/worker/http',
    body: {'scope': scope, 'grant': hashJson(rule), 'body': body},
    timeout: const Duration(seconds: 18),
  );

  Future<void> commitRecords(
    String scope,
    String worldKey,
    List<Json> writes,
  ) async {
    await _post(
      '/internal/worker/records',
      body: {'scope': scope, 'worldKey': worldKey, 'writes': writes},
    );
  }

  Future<({Uint8List bytes, bool isBinary})?> loadCheckpoint(
    String scope,
    String worldKey,
  ) async {
    final res = await _post(
      '/internal/worker/checkpoint',
      body: {'scope': scope, 'worldKey': worldKey, 'op': 'load'},
    );
    final raw = res['checkpoint'];
    if (raw == null) return null;
    if (raw is! String) {
      throw const FormatException('Invalid checkpoint payload.');
    }
    return (
      bytes: Uint8List.fromList(base64Decode(raw)),
      isBinary: res['isBinary'] != false,
    );
  }

  Future<void> saveCheckpoint(
    String scope,
    String worldKey,
    Uint8List bytes, {
    required bool isBinary,
  }) async {
    await _post(
      '/internal/worker/checkpoint',
      body: {
        'scope': scope,
        'worldKey': worldKey,
        'op': 'save',
        'bytes': base64Encode(bytes),
        'isBinary': isBinary,
      },
    );
  }

  final HttpClient _client;
  final bool _ownsClient;

  static const int _maxCachedScopes = 1024;
  static const int _maxResponseBytes = 150000;

  final _repositories = LinkedHashMap<String, Repository>();
  final _ensuring = <String, Future<Repository?>>{};

  void close() {
    if (_ownsClient) _client.close(force: true);
  }

  Uri _origin(String? value) {
    final uri = value == null || value.isEmpty ? null : Uri.tryParse(value);
    final isLoopbackHttp =
        allowPrivateNetwork &&
        uri != null &&
        uri.scheme == 'http' &&
        const {'127.0.0.1', '::1', 'localhost'}.contains(uri.host);
    if (uri == null ||
        (uri.scheme != 'https' && !isLoopbackHttp) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !const ['', '/'].contains(uri.path)) {
      throw const Refused(503, 'Invalid authority host configuration.');
    }
    return Uri.parse(uri.origin);
  }

  Future<Json> _post(
    String path, {
    required Json body,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final request = await _client
        .postUrl(_node.resolve(path))
        .timeout(const Duration(seconds: 10));
    request.followRedirects = false;
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer $_internalToken',
    );
    request.headers.contentType = ContentType.json;
    request.add(utf8.encode(jsonEncode(body)));
    return _send(request, timeout);
  }

  Future<Json> _get(Uri url) async {
    const timeout = Duration(seconds: 10);
    final request = await _client.getUrl(url).timeout(timeout);
    request.followRedirects = false;
    return _send(request, timeout);
  }

  Future<Json> _send(HttpClientRequest request, Duration timeout) async {
    final response = await request.close().timeout(timeout);
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 10))) {
      if (bytes.length + chunk.length > _maxResponseBytes) {
        throw const Refused(502, 'Authority response exceeded size limit.');
      }
      bytes.addAll(chunk);
    }
    final text = utf8.decode(bytes);
    final decoded = text.isEmpty ? const <String, dynamic>{} : jsonDecode(text);
    final payload = decoded is Map
        ? Map<String, dynamic>.from(decoded)
        : <String, dynamic>{'value': decoded};
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw RpcError(response.statusCode, payload);
    }
    return payload;
  }

  Uri get _node {
    final nodeRaw = _nodeOriginRaw;
    final internalToken = _internalToken;
    if (nodeRaw == null ||
        nodeRaw.isEmpty ||
        internalToken == null ||
        internalToken.isEmpty) {
      throw const Refused(
        503,
        'This host has no authority service configured.',
      );
    }
    return _origin(nodeRaw);
  }

  /// Provision the account on cold wake. Concurrent worlds of one game
  /// share this request. No worker access token is issued.
  Future<void> ensureGameAuthority(String scope) async {
    await _ensuring.putIfAbsent(
      scope,
      () => _resolveRepository(scope, ensure: true).whenComplete(() {
        _ensuring.remove(scope);
      }),
    );
  }

  /// Look up the public repository without creating an account.
  Future<Repository?> open(String scope) =>
      _resolveRepository(scope, ensure: false);

  Future<Repository?> _resolveRepository(
    String scope, {
    required bool ensure,
  }) async {
    final cached = _repositories.remove(scope);
    if (cached != null) {
      _repositories[scope] = cached;
      return cached;
    }
    try {
      final response = await _post(
        '/internal/worker/authority',
        body: {'scope': scope, if (ensure) 'ensure': true},
      );
      final did = string(response['did'], fallback: '');
      final pds = _origin(string(response['pdsUrl'], fallback: ''));
      if (!RegExp(r'^did:plc:[a-z2-7]{24}$').hasMatch(did)) {
        throw const Refused(502, 'Unexpected authority DID.');
      }
      final repo = Repository._(this, did, pds);
      _repositories[scope] = repo;
      if (_repositories.length > _maxCachedScopes) {
        _repositories.remove(_repositories.keys.first);
      }
      return repo;
    } on RpcError catch (error) {
      if (!ensure && error.status == 404 && error.code == 'not_provisioned')
        return null;
      throw Refused(error.status, 'Authority lookup failed.');
    }
  }
}

/// Public, read-only access to the game's PDS records.
class Repository {
  Repository._(this._authorities, this.did, this.pds);
  final Authorities _authorities;
  final String did;
  final Uri pds;

  Future<Json?> record(String collection, String key) async {
    try {
      return await _authorities._get(
        pds
            .resolve('/xrpc/com.atproto.repo.getRecord')
            .replace(
              queryParameters: {
                'repo': did,
                'collection': collection,
                'rkey': key,
              },
            ),
      );
    } on RpcError catch (error) {
      if ((error.status == 400 || error.status == 404) &&
          error.code == 'RecordNotFound')
        return null;
      rethrow;
    }
  }
}
