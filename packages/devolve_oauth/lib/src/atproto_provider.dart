import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:atproto_oauth_client/atproto_oauth_client.dart';
import 'package:atproto_oauth_client/http_utils.dart' show readBoundedStream;
import 'package:crypto/crypto.dart';
import 'package:devolve_atproto/player_service_auth.dart';
import 'package:http/http.dart' as http;

import 'did_web_client.dart';

/// Immutable metadata for one game's confidential player client.
typedef PlayerOAuthClient = ({
  String id,
  String name,
  List<String> collections,
});

/// An in-flight (or completed) atproto sign-in on the node.
///
/// The flow ID identifies a short-lived authorization. Result redemption
/// also checks the browser binding or the relevant handoff proof.
class AtprotoAuthFlow {
  AtprotoAuthFlow._({
    required this.id,
    required this.worldKey,
    required this.creator,
    required this.panel,
    required this.playerOnly,
    required this.expiresAt,
    required this.browserSecretHash,
    required String browserSecret,
    this.operatorPort,
    this.operatorReturn,
    this.publisherSecret = false,
    this.publisher = false,
    this.popupOrigin,
    this.handoffChallenge,
    this.playerReturn,
    this.clientIp,
  }) : _browserSecret = browserSecret; // ignore: prefer_initializing_formals

  final String id;
  final String worldKey;
  final bool creator;

  /// Panel sign-in (`/panel`): instead of a world join token, the
  /// completed flow mints a `ps_` panel session for the verified DID.
  final bool panel;
  final bool playerOnly;

  /// Loopback destination of a native operator login.
  final int? operatorPort;

  /// Fixed HTTPS callback for the operator console.
  final Uri? operatorReturn;

  bool get operator => operatorPort != null || operatorReturn != null;
  final bool publisherSecret;
  final bool publisher;
  String? _operatorCode;
  String? get operatorCode => _operatorCode;

  bool matchesOperatorCode(String? code) {
    final expected = _operatorCode;
    return expected != null &&
        code != null &&
        _constantTimeEquals(code, expected);
  }

  final DateTime expiresAt;

  /// SHA-256 hex digest of the first-party browser-binding cookie secret.
  final String browserSecretHash;

  /// Optional validated `window.opener.postMessage` target origin for web
  /// popup flows.
  final String? popupOrigin;

  final String? handoffChallenge;
  final Uri? playerReturn;

  /// Optional client IP bucket for per-IP active-flow limits.
  final String? clientIp;

  String? _browserSecret;

  /// Consumes and returns the one-time browser-binding secret so the
  /// listener can set the first-party cookie on top-level navigation.
  String? takeBrowserSecret() {
    final secret = _browserSecret;
    _browserSecret = null;
    return secret;
  }

  /// Constant-time check that [secret] hashes to [browserSecretHash].
  bool matchesBrowserSecret(String? secret) {
    if (secret == null || secret.isEmpty) return false;
    final digest = sha256.convert(utf8.encode(secret)).toString();
    return _constantTimeEquals(digest, browserSecretHash);
  }

  Uri? authorizationUrl;
  OAuthClient? client;
  http.Client? _httpClient;
  PlayerRepository? _pendingRepository;
  OAuthStateStore? states;
  String? resolvedHandle;

  Map<String, dynamic>? result; // status: ok
  Map<String, dynamic>? error; // status: error
  bool get done => result != null || error != null;

  void _closeHttp() {
    _httpClient?.close();
    _httpClient = null;
  }

  void _discard() {
    _closeHttp();
    _pendingRepository?.close();
    _pendingRepository = null;
    client = null;
    states = null;
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

/// Records the OAuth `state` values a flow creates so `/auth/callback`
/// can route the authorization server's redirect back to its flow.
final class _FlowStateStore implements OAuthStateStore {
  final _contexts = <String, OAuthContext>{};
  void Function(String state)? onNew;

  @override
  Future<void> set(String key, OAuthContext context) async {
    _contexts[key] = context;
    onNew?.call(key);
  }

  @override
  Future<OAuthContext?> find(String key) async => _contexts[key];

  @override
  Future<void> delete(String key) async => _contexts.remove(key);
}

/// The node's atproto auth provider: an OAuth **client** (web/server shape,
/// confidential via `private_key_jwt`) that turns a verified AT Protocol
/// sign-in into a normal node join token whose claims include the DID.
///
/// Surface (served by [SessionListener]):
/// - `GET /oauth/client.json` — the client metadata document; the
///   `client_id` **is** its URL, per the atproto OAuth profile.
/// - `GET /oauth/jwks.json` — the public half of [keys].
/// - `GET /auth/start?handle=…&room=…&creator=…` — resolve → AS metadata →
///   PAR → authorization URL.
/// - `GET /auth/callback?code&state&iss` — PKCE + DPoP + client-assertion
///   code exchange; extracts the DID from the token response `sub`.
/// - `GET /auth/result?flow=…` — polling endpoint for the client helper.
///
/// In-flight flows live in process memory: a node restart drops them (the
/// user signs in again). `atproto_oauth` verifies `iss` (RFC 9207), PKCE
/// and that `sub` is the DID the flow was started for.
///
/// **Discovery chain** (`atproto_oauth` + `atproto_oauth_client`):
/// handle → DID (entryway XRPC) → PDS (DID document) →
/// `GET <PDS>/.well-known/oauth-protected-resource` (RFC 9728) →
/// `authorization_servers[0]` is the authorization server →
/// `GET <AS>/.well-known/oauth-authorization-server` → PAR. Sharded PDS
/// hosts (Bluesky's `*.host.bsky.network`) publish the real AS
/// (`https://bsky.social`) only there; a PDS with no such document is
/// its own AS (self-hosted topology) — [DiscoveryClient] falls back to
/// the PDS origin in that case. `entrywayUrl` stays what it always was:
/// the handle-resolution XRPC endpoint (in `atproto_oauth_client`); it
/// never bypassed AS discovery and still does not — the PDS's own
/// protected-resource declaration wins, so accounts on third-party
/// PDSs keep resolving to their real AS.
class AtprotoAuthProvider {
  AtprotoAuthProvider({
    required this.publicBaseUrl,
    required this.keys,
    required IdentityResolver identityResolver,
    http.Client Function()? httpClientFactory,
    this.clientName = 'devolve appview',
    this.flowTtl = const Duration(minutes: 5),
    this.maxActiveFlows = 512,
    this.maxActiveFlowsPerIp = 8,
    this.allowPrivateNetwork = false,
    this.repoWriteScope = false,
    this.guestResume,
    this.mintSession,
  }) : _resolver = identityResolver,
       _httpClientFactory =
           httpClientFactory ??
           (allowPrivateNetwork ? http.Client.new : SafeHttpClient.new);

  /// The node's public origin (e.g. `https://worlds.example.com`) — the
  /// base for the client metadata document and the OAuth redirect URI.
  /// Production authorization servers require https here. Assign once at
  /// boot if the port is not known at construction (the listener must be
  /// bound before flows start).
  String publicBaseUrl;

  /// When true (node config `publishEvents.enabled`), sign-in requests the
  /// repo-write scope (`atproto repo`) so match events can be published to
  /// the player's repo (`match_events.dart`). Off by default: sessions stay
  /// read-only identity grants, and the wider scope is only ever requested
  /// when the node operator explicitly enabled publishing. The
  /// authorization server still shows the player what is being asked; per
  /// event, the publisher additionally requires the player's consent.
  final bool repoWriteScope;

  /// Identity linking (docs/identity.md → "Signing in with Bluesky"):
  /// called with the verified DID after a successful PANEL sign-in;
  /// when it returns extra fields (a `gs_` session for a linked guest
  /// DID) they are merged into the flow result the client polls. Null
  /// when the operator did not enable linking.
  final Future<Map<String, dynamic>?> Function(String did)? guestResume;

  /// Optional callback invoked on successful OAuth completion to mint an
  /// application-level session token for the verified Bluesky DID.
  final String Function(String did, String? handle)? mintSession;

  /// Private ES256 key (JWKS at `/oauth/jwks.json`); signs client
  /// assertions for confidential token requests.
  final ClientKeys keys;

  final IdentityResolver _resolver;
  final http.Client Function() _httpClientFactory;
  final String clientName;
  final Duration flowTtl;
  final int maxActiveFlows;
  final int maxActiveFlowsPerIp;
  final bool allowPrivateNetwork;

  final _flows = <String, AtprotoAuthFlow>{};
  final _flowsByState = <String, AtprotoAuthFlow>{};

  /// Resolves a handle (or DID) through the node's configured identity
  /// resolver — the panel uses it to turn a typed handle into a DID
  /// when promoting an admin.
  Future<ResolvedIdentity> resolveIdentity(String input) =>
      _resolver.resolve(input);

  /// DID → PDS origin learned at sign-in, for profile prefetches (bounded).
  final _pdsByDid = <String, String>{};
  static const _maxRetainedPds = 4096;

  void _recordPds(String did, String pds) {
    _pdsByDid.remove(did);
    if (_pdsByDid.length >= _maxRetainedPds) {
      _pdsByDid.remove(_pdsByDid.keys.first);
    }
    _pdsByDid[did] = pds;
  }

  /// DID → OAuth session, retained **only** when [repoWriteScope] is on,
  /// so match events can be published to the player's repo later
  /// (`match_events.dart`). Memory-only and small (bounded below): a node
  /// restart drops them and affected players simply sign in again. Never
  /// populated in the default read-only mode — those sessions stay
  /// single-purpose (identity) and are discarded, as before.
  final _sessionsByDid = <String, OAuthSession>{};
  static const _maxRetainedSessions = 64;

  /// The retained write-capable session for [did], or null when the node
  /// runs read-only (the default) or the player signed in before the
  /// flag was enabled.
  OAuthSession? sessionFor(String did) => _sessionsByDid[did];

  /// The PDS origin [did] last authenticated from, or null.
  String? pdsOf(String did) => _pdsByDid[did];

  final _playerRepositories = <String, PlayerRepository>{};

  void _retainPlayerRepository(String token, PlayerRepository repo) {
    if (_playerRepositories.length >= 4096) {
      _playerRepositories.remove(_playerRepositories.keys.first)?.close();
    }
    _playerRepositories.remove(token)?.close();
    _playerRepositories[token] = repo;
  }

  void closePlayerRepository(String token) {
    _playerRepositories.remove(token)?.close();
  }

  PlayerRepository? playerRepository(String token) {
    final repo = _playerRepositories.remove(token);
    if (repo == null) return null;
    if (DateTime.now().isAfter(repo.expiresAt)) {
      repo.close();
      return null;
    }
    _playerRepositories[token] = repo;
    return repo;
  }

  void close() {
    for (final flow in _flows.values) {
      flow._discard();
    }
    for (final repo in _playerRepositories.values) {
      repo.close();
    }
    _flows.clear();
    _flowsByState.clear();
    _playerRepositories.clear();
  }

  String get clientId => '$publicBaseUrl/oauth/client.json';
  String get playerClientId => '$publicBaseUrl/oauth/player.json';
  static const playerClientPath = '/oauth/player';

  /// The client metadata document (atproto OAuth profile, web client).
  String get _publisherScope {
    final host = Uri.parse(publicBaseUrl).host;
    return 'rpc:gg.devolve.auth.createPublisherSession?aud=${Uri.encodeComponent("did:web:$host#devolve")}';
  }

  Map<String, dynamic> clientMetadata({
    bool sdkPlayer = false,
    PlayerOAuthClient? playerClient,
  }) => {
    'client_id': playerClient != null
        ? '$publicBaseUrl$playerClientPath/${playerClient.id}.json'
        : (sdkPlayer ? playerClientId : clientId),
    'client_name':
        playerClient?.name ?? (sdkPlayer ? '$clientName player' : clientName),
    'application_type': 'web',
    'client_uri': publicBaseUrl,
    'redirect_uris': ['$publicBaseUrl/auth/callback'],
    'grant_types': const ['authorization_code', 'refresh_token'],
    'response_types': const ['code'],
    'scope': sdkPlayer || playerClient != null
        ? playerRepositoryScopes(
            playerClient?.collections ?? const [],
          ).join(' ')
        : '${repoWriteScope ? 'atproto repo' : 'atproto'} $_publisherScope',
    'token_endpoint_auth_method': 'private_key_jwt',
    // REQUIRED by the atproto OAuth spec for private_key_jwt clients;
    // bsky.social rejects PAR without it (invalid_client_metadata).
    // Must match the JWKS key algorithm (ES256 P-256 keys).
    'token_endpoint_auth_signing_alg': 'ES256',
    'jwks_uri': '$publicBaseUrl/oauth/jwks.json',
    'dpop_bound_access_tokens': true,
  };

  Map<String, dynamic> publicJwks() => keys.publicJwks();

  bool _expired(AtprotoAuthFlow flow) =>
      DateTime.now().toUtc().isAfter(flow.expiresAt);

  void _dropExpired() {
    _flows.removeWhere((_, flow) {
      if (!_expired(flow)) return false;
      flow._discard();
      return true;
    });
    _flowsByState.removeWhere((_, flow) => _expired(flow));
  }

  /// Resolves the handle and pushes the authorization request. Throws
  /// [OAuthException]/[IdentityException] with an operator-safe message on
  /// failure (unknown handle, unreachable PDS, PAR rejected).
  ///
  /// [panel] starts a panel sign-in (no world binding; the completed flow
  /// mints a `ps_` session token instead of a join token).
  Future<AtprotoAuthFlow> start({
    required String handle,
    String worldKey = '',
    bool creator = false,
    bool panel = false,
    bool playerOnly = false,
    int? operatorPort,
    Uri? operatorReturn,
    bool publisherSecret = false,
    bool publisher = false,
    String? popupOrigin,
    String? handoffChallenge,
    Uri? playerReturn,
    PlayerOAuthClient? playerClient,
    String? clientIp,
  }) async {
    _dropExpired();
    if (clientIp != null && maxActiveFlowsPerIp > 0) {
      var ipCount = 0;
      for (final existing in _flows.values) {
        if (!existing.done && existing.clientIp == clientIp) {
          ipCount++;
        }
      }
      if (ipCount >= maxActiveFlowsPerIp) {
        throw StateError('Too many active OAuth flows for this client.');
      }
    }
    if (_flows.length >= maxActiveFlows) {
      // Evict the oldest uncompleted flow (or oldest overall) so an attacker
      // cannot globally lock out new sign-ins by filling the flow table.
      String? evictId;
      for (final entry in _flows.entries) {
        if (!entry.value.done) {
          evictId = entry.key;
          break;
        }
      }
      evictId ??= _flows.keys.first;
      final evicted = _flows.remove(evictId);
      if (evicted != null) {
        evicted._discard();
        _flowsByState.removeWhere((_, f) => identical(f, evicted));
      }
    }
    final browserSecret = _randomSecret(32);
    final browserSecretHash = sha256
        .convert(utf8.encode(browserSecret))
        .toString();
    final flow = AtprotoAuthFlow._(
      id: _flowId(),
      worldKey: worldKey,
      creator: creator,
      panel: panel,
      playerOnly: playerOnly,
      operatorPort: operatorPort,
      operatorReturn: operatorReturn,
      publisherSecret: publisherSecret,
      publisher: publisher,
      expiresAt: DateTime.now().toUtc().add(flowTtl),
      browserSecret: browserSecret,
      browserSecretHash: browserSecretHash,
      popupOrigin: popupOrigin,
      handoffChallenge: handoffChallenge,
      playerReturn: playerReturn,
      clientIp: clientIp,
    );
    // Reserve the flow slot synchronously before awaiting outbound PAR calls.
    _flows[flow.id] = flow;
    final states = flow.states = _FlowStateStore()
      ..onNew = (state) {
        if (_flowsByState[state] == null) _flowsByState[state] = flow;
      };
    // The full atproto discovery chain rides this client:
    // handle → DID → PDS → protected-resource hop (with the PDS-as-AS
    // fallback for single-server deployments, [DiscoveryClient])
    // → AS metadata → PAR. See the class doc.
    final inner = DiscoveryClient(_httpClientFactory());
    flow._httpClient = inner;
    final metadata = OAuthClientMetadata.fromJson({
      ...clientMetadata(
        sdkPlayer: playerReturn != null,
        playerClient: playerClient,
      ),
      if (playerReturn == null)
        'scope': publisher
            ? 'atproto $_publisherScope'
            : (playerOnly ||
                      flow.operator ||
                      handoffChallenge != null ||
                      !repoWriteScope
                  ? 'atproto'
                  : 'atproto repo'),
    });
    final client = OAuthClient(
      metadata,
      httpClient: ConfidentialClient(
        keys: keys,
        clientId: metadata.clientId,
        inner: inner,
      ),
      identityResolver: _resolver,
      stateStore: states,
      allowPrivateNetwork: allowPrivateNetwork,
    );
    flow.client = client;
    try {
      flow.authorizationUrl = await client.authorize(handle.trim());
    } catch (_) {
      flow._closeHttp();
      _flows.remove(flow.id);
      _flowsByState.removeWhere((_, f) => identical(f, flow));
      rethrow;
    }
    flow.resolvedHandle = handle.trim();
    return flow;
  }

  /// Handles the authorization server's redirect: code exchange with PKCE
  /// (+ DPoP and the client assertion). Returns the flow on success, null
  /// when the state is unknown/expired. On exchange failure the flow is
  /// terminal (error result) — retrying needs a new `/auth/start`.
  Future<AtprotoAuthFlow?> complete(Uri callbackUri) async {
    final state = callbackUri.queryParameters['state'];
    if (state == null) return null;
    final flow = _flowsByState[state];
    if (flow == null || flow.done || _expired(flow)) return null;
    try {
      final session = await flow.client!.callback(callbackUri.toString());
      if (flow.publisher) {
        if (flow.handoffChallenge == null ||
            flow.operator ||
            flow.playerOnly ||
            !session.scope.split(RegExp(r'\s+')).contains(_publisherScope)) {
          throw StateError('Publisher permission was not granted.');
        }
        flow.result = {
          'status': 'ok',
          'purpose': 'publisher',
          'did': session.sub,
        };
        return flow;
      }
      if (flow.playerReturn != null) {
        final scopes = flow.client!.metadata.scope.split(' ');
        if (!session.scope.split(RegExp(r'\s+')).toSet().containsAll(scopes)) {
          throw const OAuthException(
            'The player did not grant the requested repository permissions.',
          );
        }
        final token = mintSession!(session.sub, flow.resolvedHandle);
        flow._pendingRepository =
            PlayerRepository._(session, flow.client!, flow._httpClient!, {
              for (final scope in scopes)
                if (scope.startsWith('repo:')) scope.substring(5),
            });
        flow._httpClient = null;
        flow.result = {
          'status': 'ok',
          'did': session.sub,
          'handle': flow.resolvedHandle,
          'pds': session.pds,
          'session': token,
        };
        return flow;
      }
      if (flow.operator) flow._operatorCode = _randomSecret(32);
      if (flow.playerOnly || flow.operator) {
        flow.result = {
          'status': 'ok',
          'purpose': flow.publisherSecret
              ? 'publisher-secret'
              : flow.operator
              ? 'operator'
              : 'player',
          'did': session.sub,
        };
        return flow;
      }
      if (flow.handoffChallenge != null) {
        flow.result = {
          'status': 'ok',
          'did': session.sub,
          'session': mintSession?.call(session.sub, flow.resolvedHandle),
        };
        return flow;
      }
      _recordPds(session.sub, session.pds);
      if (repoWriteScope) {
        if (_sessionsByDid.length >= _maxRetainedSessions &&
            !_sessionsByDid.containsKey(session.sub)) {
          _sessionsByDid.remove(_sessionsByDid.keys.first);
        }
        _sessionsByDid[session.sub] = session;
      }
      final result = <String, dynamic>{
        'status': 'ok',
        'did': session.sub,
        if (flow.resolvedHandle != null) 'handle': flow.resolvedHandle,
        'pds': session.pds,
        if (mintSession != null)
          'session': mintSession!(session.sub, flow.resolvedHandle),
      };
      if (guestResume != null) {
        try {
          result.addAll(await guestResume!(session.sub) ?? const {});
        } on Exception catch (error) {
          stderr.writeln(
            'devolve-server: guest resume for ${session.sub} failed: $error',
          );
        }
      }
      flow.result = result;
    } on OAuthException catch (error) {
      flow.error = {
        'code': 'auth_failed',
        // OAuthException messages never carry token bodies (the library
        // scrubs them), but stay defensive anyway.
        'message': error.message.length > 200
            ? 'Authorization failed.'
            : error.message,
      };
    } catch (_) {
      flow.error = {'code': 'auth_failed', 'message': 'Authorization failed.'};
    } finally {
      if (flow.playerReturn != null) flow._operatorCode = _randomSecret(32);
      flow._closeHttp();
      flow.client = null;
      flow.states = null;
    }
    return flow;
  }

  /// Looks up a non-expired flow by its opaque [flowId].
  AtprotoAuthFlow? flowFor(String flowId) {
    final flow = _flows[flowId];
    if (flow == null) return null;
    if (_expired(flow)) {
      consumeFlow(flow);
      return null;
    }
    return flow;
  }

  /// Looks up a non-expired, uncompleted flow by its OAuth `state` parameter.
  AtprotoAuthFlow? flowForState(String state) {
    final flow = _flowsByState[state];
    if (flow == null || flow.done || _expired(flow)) return null;
    return flow;
  }

  /// Removes a completed flow from memory (e.g. after `postMessage` delivery).
  void consumeFlow(AtprotoAuthFlow flow) {
    _flows.remove(flow.id);
    _flowsByState.removeWhere((_, f) => identical(f, flow));
    flow._discard();
  }

  /// The polling result: `pending` (null), a completed credential map, or
  /// a terminal error map. Terminal results are consumed on read to prevent
  /// replay of completed credentials.
  Map<String, dynamic>? result(
    String flowId, {
    String? browserSecret,
    bool requireBrowserSecret = false,
    String? handoffVerifier,
    String? operatorCode,
  }) {
    final flow = flowFor(flowId);
    if (flow == null) {
      return {
        'status': 'error',
        'error': {'code': 'not_found', 'message': 'unknown or expired flow'},
      };
    }
    final challenge = flow.handoffChallenge;
    final verified = challenge == null
        ? !requireBrowserSecret || flow.matchesBrowserSecret(browserSecret)
        : handoffVerifier != null &&
              RegExp(r'^[0-9a-f]{64}$').hasMatch(handoffVerifier) &&
              AtprotoAuthFlow._constantTimeEquals(
                sha256.convert(utf8.encode(handoffVerifier)).toString(),
                challenge,
              );
    if (!verified ||
        ((flow.operator || flow.playerReturn != null) &&
            !flow.matchesOperatorCode(operatorCode))) {
      return {
        'status': 'error',
        'error': {
          'code': 'browser_mismatch',
          'message': 'browser session mismatch',
        },
      };
    }
    if (flow.result != null) {
      if (flow._pendingRepository case final repo?) {
        _retainPlayerRepository(flow.result!['session'] as String, repo);
        flow._pendingRepository = null;
      }
      consumeFlow(flow);
      return flow.result;
    }
    if (flow.error != null) {
      consumeFlow(flow);
      return {'status': 'error', 'error': flow.error};
    }
    return null;
  }

  static String _flowId() => _randomSecret(18);

  static String _randomSecret(int byteLength) {
    final random = Random.secure();
    return base64Url
        .encode(List.generate(byteLength, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }
}

/// The OAuth grant for one SDK session, kept separate from other logins even
/// when they used the same DID. Only AppView sends requests with this grant.
final class PlayerRepository {
  PlayerRepository._(
    OAuthSession session,
    OAuthClient client,
    this._transport,
    this._collections,
  ) : did = session.sub,
      pds = Uri.parse(session.pds),
      _session = OAuthSessionManager.fromSession(session, client: client);

  final String did;
  final Uri pds;
  final OAuthSessionManager _session;
  final http.Client _transport;
  final Set<String> _collections;
  final expiresAt = DateTime.now().add(const Duration(days: 30));

  bool canWriteCollection(Object? collection) =>
      _collections.contains(collection);

  Future<http.StreamedResponse> send(
    String method,
    String operation, {
    Map<String, String>? query,
    Uint8List? body,
    String? contentType,
  }) async {
    final url = pds.resolve('/xrpc/$operation').replace(queryParameters: query);
    Future<http.StreamedResponse> request() async {
      final headers = await _session.buildAuthHeaders(url, method);
      final request = http.Request(method, url)
        ..followRedirects = false
        ..headers.addAll(headers);
      if (body != null) request.bodyBytes = body;
      if (contentType != null) request.headers['content-type'] = contentType;
      return _transport.send(request).timeout(const Duration(seconds: 30));
    }

    var response = await request();
    final nonce = response.headers['dpop-nonce'];
    if (nonce != null) {
      await _session.reportDpopNonce(url, nonce);
      if (response.statusCode == 400 || response.statusCode == 401) {
        // A nonce challenge rejected the operation before it was processed.
        final error = await readBoundedStream(
          response.stream,
          maxBytes: 64 * 1024,
        );
        Object? decoded;
        try {
          decoded = jsonDecode(utf8.decode(error));
        } on FormatException {
          // Preserve non-JSON PDS errors as upstream responses.
        }
        if (decoded is Map && decoded['error'] == 'use_dpop_nonce') {
          response = await request();
          final next = response.headers['dpop-nonce'];
          if (next != null) await _session.reportDpopNonce(url, next);
        } else {
          return http.StreamedResponse(
            Stream.value(error),
            response.statusCode,
          );
        }
      }
    }
    return response;
  }

  void close() => _transport.close();
}
