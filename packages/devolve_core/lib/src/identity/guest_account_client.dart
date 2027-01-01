import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:devolve_realtime/client.dart' show RealtimeEndpointPolicy;

import '../records/public_records.dart';
import 'es256.dart';
import 'guest_account_store.dart';
import 'player_oauth.dart' show signInPlayer;
import 'guest_account_store_memory.dart'
    if (dart.library.js_interop) 'guest_account_store_web.dart';

/// Why a guest identity call failed. [unknownDid] marks a DID the node
/// no longer knows (deleted store, wrong node) — [DevolveIdentity]
/// treats it as "create a fresh account". [body] is the node's JSON error
/// body when there was one (a `recovery_required` challenge carries the
/// DID and nonce in it).
final class GuestIdentityException implements Exception {
  const GuestIdentityException(
    this.message, {
    this.code,
    this.statusCode,
    this.unknownDid = false,
    this.body = const {},
  });
  final String message;
  final String? code;
  final int? statusCode;
  final bool unknownDid;
  final Map<String, dynamic> body;
  @override
  String toString() => message;
}

/// A live guest session: the `gs_` bearer plus the account facts — and,
/// when the node hands one over, the PDS access token for the guest's OWN
/// repo (`docs/guest_pds_access.md`): `pdsUrl` + `pdsAccessJwt`, with which
/// the app writes the player's records itself. Absent on a node without
/// `ident` token issuance; [canWritePds] says which.
final class GuestPlayerSession implements PlayerSession {
  GuestPlayerSession({
    required this.did,
    required this.handle,
    required this.session,
    required this.sessionExpiresAt,
    this.pdsUrl,
    this.pdsAccessJwt,
    this.pdsClient,
  });

  @override
  final String did;
  final String handle;
  final String session;
  final DateTime sessionExpiresAt;

  /// The PDS hosting the guest's repo, when the node sent one.
  final Uri? pdsUrl;

  /// The PDS-issued access token for the guest's own repo (short-lived;
  /// every `ensureGuest` re-issues one).
  final String? pdsAccessJwt;

  /// Optional default HTTP client for PDS writes/uploads (tests).
  final http.Client? pdsClient;

  bool get canWritePds => pdsAccessJwt != null && pdsUrl != null;

  PlayerSession _pdsSession(http.Client? client) {
    if (!canWritePds) {
      throw StateError('The guest session has no PDS credential.');
    }
    return PlayerSession.withAccessToken(
      did: did,
      pdsUrl: pdsUrl!,
      accessToken: pdsAccessJwt!,
      client: client ?? pdsClient,
    );
  }

  @override
  PublicPlayerRecords publicRecords(String collection, {http.Client? client}) =>
      _pdsSession(client).publicRecords(collection);

  @override
  Future<Blob> uploadBlob(
    Uint8List bytes, {
    required String mimeType,
    http.Client? client,
  }) => _pdsSession(client).uploadBlob(bytes, mimeType: mimeType);

  /// The session an OAuth panel sign-in resumes for a LINKED guest
  /// (`/ident/link` / `/auth/result` extras: `guestDid`, `guestSession`,
  /// `guestSessionExpiresAt`, `guestHandle`, `guestPdsUrl`,
  /// `guestAccessJwt`), or null when the map carries none.
  static GuestPlayerSession? fromLinkedGuest(Map<String, dynamic> json) {
    final did = json['guestDid'];
    final session = json['guestSession'];
    final until = json['guestSessionExpiresAt'];
    if (did is! String || session is! String || until is! String) {
      return null;
    }
    final expiresAt = DateTime.tryParse(until);
    if (expiresAt == null) return null;
    final pds = json['guestPdsUrl'];
    final token = json['guestAccessJwt'];
    return GuestPlayerSession(
      did: did,
      handle: (json['guestHandle'] as String?) ?? '',
      session: session,
      sessionExpiresAt: expiresAt,
      pdsUrl: pds is String ? Uri.tryParse(pds) : null,
      pdsAccessJwt: token is String ? token : null,
    );
  }
}

/// The guest identity ladder as one client call
/// (`docs/identity.md`, the Dart counterpart of the TS
/// `deviceAccount` manager): restore-or-create a device account
/// against a node's `/ident/*` surface and keep its `gs_` session
/// renewed, with the ES256 recovery key held in a [GuestAccountStore].
///
/// - [ensureGuest] — restore the stored account (recovery proof via
///   nonce + ES256 assertion) or create a fresh one; returns a live
///   session. A stored-but-unknown DID falls through to creation.
/// - [recover] — restore only (fails with [GuestIdentityException]
///   when nothing is stored).
/// - [playUrl] — a fresh DID-bearing one-time join ticket for a world,
///   the input for [WorldClient.ticketRefresher].
final class DevolveIdentity {
  DevolveIdentity({
    required this.nodeUrl,
    http.Client? httpClient,
    GuestAccountStore? store,
    this.clock = _systemClock,
    this.nonceRetries = 1,
  }) : _http = httpClient ?? http.Client(),
       _store = store ?? defaultGuestAccountStore(nodeUrl);

  /// The node's public origin (`https://worlds.example.com`).
  final Uri nodeUrl;
  final http.Client _http;
  final GuestAccountStore _store;

  /// Injectable clock (tests).
  final DateTime Function() clock;

  /// How often to retry a consumed/expired nonce (races with another
  /// tab) before giving up.
  final int nonceRetries;

  /// The account store (also `clear`-able for sign-out).
  GuestAccountStore get store => _store;

  /// The stored account, if any — read-only view for UI.
  Future<GuestDeviceAccount?> currentAccount() => _withStore(_store.load);

  // A load can also migrate a legacy key into the vault. Order all store
  // operations, but never make logout wait for an outstanding network request.
  Future<void> _storage = Future.value();
  int _generation = 0;

  void cancelPendingGuestRequests() => _generation++;

  Future<T> _withStore<T>(Future<T> Function() action) {
    final result = _storage.then((_) => action());
    _storage = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  void _checkGeneration(int generation) {
    if (generation != _generation) {
      throw const GuestIdentityException(
        'Guest request superseded by a session change.',
        code: 'superseded',
      );
    }
  }

  Future<void> _save(GuestDeviceAccount account, int generation) async {
    await _withStore(() async {
      if (generation == _generation) await _store.save(account);
    });
    if (generation != _generation) {
      final token = account.session;
      if (token != null) await revokeSession(token);
      _checkGeneration(generation);
    }
  }

  /// Revoke one AppView session, leaving other devices signed in.
  Future<void> revokeSession(String token) async {
    if (token.isEmpty) return;
    final response = await _post(
      nodeUrl.resolve('/ident/logout'),
      headers: {'Authorization': 'Bearer $token'},
      body: '',
    ).timeout(const Duration(seconds: 10));
    if (response.statusCode == 401) return; // Already expired or invalid.
    if (response.statusCode != 200 ||
        _decode(response, unknownDid: false)['ok'] != true) {
      throw const GuestIdentityException('AppView did not confirm logout.');
    }
  }

  /// Drop cached bearers while preserving the device key unless requested.
  Future<void> signOut({String? bearerSession, bool clearGuest = false}) async {
    cancelPendingGuestRequests();
    final tokens = <String>{?bearerSession};
    final local = _withStore(() async {
      GuestDeviceAccount? saved;
      try {
        saved = await _store.load();
        if (saved?.session case final token?) tokens.add(token);
      } finally {
        if (clearGuest) await _store.clear();
      }
      if (!clearGuest && saved != null && saved.session != null) {
        await _store.save(
          GuestDeviceAccount(
            did: saved.did,
            handle: saved.handle,
            recoveryKey: saved.recoveryKey,
          ),
        );
      }
    });
    try {
      await local;
    } finally {
      await Future.wait(tokens.map(revokeSession));
    }
  }

  Future<PlayerSession> signIn({required String handle, String? game}) =>
      signInPlayer(nodeUrl, _http, handle, game: game);

  /// Restores the stored account or creates a fresh device account.
  Future<GuestPlayerSession> ensureGuest({
    String? handle,
    String? world,
    String? challengeToken,
  }) async {
    final generation = _generation;
    final saved = await currentAccount();
    _checkGeneration(generation);
    if (saved != null) {
      try {
        return await _recover(saved, generation, world: world);
      } on GuestIdentityException catch (error) {
        if (!error.unknownDid) rethrow;
        // Unknown DID on this node. Keep the KEY: if the node knows it
        // (a store that lost the right DID), create's recovery-before-mint
        // hands the real DID back; otherwise the key simply gets a new
        // account on this node.
        _checkGeneration(generation);
        return _create(
          generation: generation,
          handle: handle,
          world: world,
          challengeToken: challengeToken,
          recoveryKey: saved.recoveryKey,
        );
      }
    }
    return _create(
      generation: generation,
      handle: handle,
      world: world,
      challengeToken: challengeToken,
    );
  }

  /// Registers a caller-generated recovery key. A retry with the same key
  /// proves control of the original account if creation already succeeded.
  Future<GuestPlayerSession> registerGuest(
    Es256KeyPair key, {
    String? handle,
    String? challengeToken,
  }) => _create(
    generation: _generation,
    handle: handle,
    challengeToken: challengeToken,
    recoveryKey: key.privateJwk,
  );

  /// Restores the stored account; no implicit creation.
  Future<GuestPlayerSession> recover({String? world}) async {
    final generation = _generation;
    final saved = await currentAccount();
    _checkGeneration(generation);
    if (saved == null) {
      throw const GuestIdentityException(
        'no stored guest account',
        code: 'no_account',
      );
    }
    return _recover(saved, generation, world: world);
  }

  /// The recovery proof for the STORED account's DID — a fresh nonce plus
  /// the ES256 assertion over it — for flows that need to prove the device
  /// key to the node outside `/ident/recover` (the Bluesky↔guest link).
  /// `{nonce, assertion}`; throws when nothing is stored.
  Future<Map<String, String>> proof({String purpose = 'recover'}) async {
    final saved = await currentAccount();
    if (saved == null) {
      throw const GuestIdentityException(
        'no stored guest account',
        code: 'no_account',
      );
    }
    return _proof(saved, purpose);
  }

  Future<Map<String, String>> _proof(
    GuestDeviceAccount saved,
    String purpose,
  ) async {
    final keys = Es256KeyPair.fromPrivateJwk(saved.recoveryKey);
    final nonce = await _fetchNonce(saved.did);
    return {
      'nonce': nonce,
      'assertion': keys.signAssertion(
        did: saved.did,
        nonce: nonce,
        now: clock(),
        audience: nodeUrl.origin,
        purpose: purpose,
      ),
    };
  }

  /// Records the association after proving control of the guest device key.
  Future<void> linkGuest({
    required String guestDid,
    required String permanentDid,
    required String bearerSession,
  }) async {
    final generation = _generation;
    final saved = await currentAccount();
    _checkGeneration(generation);
    if (saved == null || saved.did != guestDid) {
      throw const GuestIdentityException(
        'The recovery key for this guest is unavailable.',
        code: 'no_account',
      );
    }
    for (var attempt = 0; ; attempt++) {
      final proof = await _proof(saved, 'link');
      _checkGeneration(generation);
      try {
        final response = await _post(
          nodeUrl.resolve('/ident/link'),
          headers: {
            'Content-Type': 'application/json',
            'Authorization': 'Bearer $bearerSession',
          },
          body: jsonEncode({
            'guestDid': guestDid,
            'permanentDid': permanentDid,
            ...proof,
          }),
        );
        final linked = _decode(response, unknownDid: false);
        if (linked['status'] != 'ok' ||
            linked['guestDid'] != guestDid ||
            linked['blueskyDid'] != permanentDid) {
          throw const GuestIdentityException(
            'AppView did not confirm the guest link.',
          );
        }
        return;
      } on GuestIdentityException catch (error) {
        if (error.code != 'invalid_nonce' || attempt >= nonceRetries) rethrow;
      }
    }
  }

  /// Mints a short-lived signed play ticket (`pt_...`) for joining
  /// `/play/<hostDid>/<tid>` as the authenticated player.
  Future<String> playTicket({
    String? bearerSession,
    String? hostDid,
    String? tid,
  }) async {
    final token = bearerSession ?? (await currentAccount())?.session;
    if (token == null || token.isEmpty) {
      throw const GuestIdentityException(
        'no active session for play ticket',
        code: 'no_session',
      );
    }
    final response = await _post(
      nodeUrl.replace(path: '/ident/play-ticket'),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: jsonEncode({
        if (hostDid != null && hostDid.isNotEmpty) 'hostDid': hostDid,
        if (tid != null && tid.isNotEmpty) 'tid': tid,
      }),
    );
    final decoded = _decode(response, unknownDid: false);
    final ticket = decoded['ticket'];
    if (ticket is! String || ticket.isEmpty) {
      throw const GuestIdentityException('node returned no play ticket');
    }
    return ticket;
  }

  Future<GuestPlayerSession> _create({
    required int generation,
    String? handle,
    String? world,
    String? challengeToken,
    Map<String, dynamic>? recoveryKey,
  }) async {
    final keys = recoveryKey == null
        ? Es256KeyPair.generate()
        : Es256KeyPair.fromPrivateJwk(recoveryKey);
    var body = <String, dynamic>{
      'rotationPubJwk': keys.publicJwk,
      'challengeToken': ?challengeToken,
      if (handle != null && handle.isNotEmpty) 'handle': handle,
      if (world != null && world.isNotEmpty) 'world': world,
    };
    Map<String, dynamic> created;
    try {
      created = await _postJson(
        '/ident/device-account',
        body,
        unknownDid: false,
      );
    } on GuestIdentityException catch (challenge) {
      // Recovery before mint (docs/guest_pds_access.md): the node knows
      // this key — a store that lost the DID but kept the key — and
      // answers with the DID and a nonce. Prove the key, get the DID back.
      if (challenge.code != 'recovery_required') rethrow;
      final did = challenge.body['did'];
      final nonce = challenge.body['nonce'];
      if (did is! String || nonce is! String) rethrow;
      created = await _postJson('/ident/device-account', {
        'rotationPubJwk': keys.publicJwk,
        'handle': ?body['handle'],
        'world': ?body['world'],
        'nonce': nonce,
        'assertion': keys.signAssertion(
          did: did,
          nonce: nonce,
          now: clock(),
          audience: nodeUrl.origin,
          purpose: 'recover',
        ),
      }, unknownDid: false);
    }
    body = created;
    final account = GuestDeviceAccount(
      did: body['did'] as String,
      handle: (body['handle'] as String?) ?? '',
      recoveryKey: keys.privateJwk,
      session: body['session'] as String?,
      sessionExpiresAt: body['sessionExpiresAt'] is String
          ? DateTime.parse(body['sessionExpiresAt'] as String)
          : null,
    );
    await _save(account, generation);
    return _sessionOf(body, account);
  }

  Future<GuestPlayerSession> _recover(
    GuestDeviceAccount account,
    int generation, {
    String? world,
  }) async {
    final keys = Es256KeyPair.fromPrivateJwk(account.recoveryKey);
    for (var attempt = 0; attempt <= nonceRetries; attempt++) {
      final nonce = await _fetchNonce(account.did);
      _checkGeneration(generation);
      final assertion = keys.signAssertion(
        did: account.did,
        nonce: nonce,
        now: clock(),
        audience: nodeUrl.origin,
        purpose: 'recover',
      );
      try {
        final body = await _postJson('/ident/recover', {
          'did': account.did,
          'nonce': nonce,
          'assertion': assertion,
          if (world != null && world.isNotEmpty) 'world': world,
        }, unknownDid: true);
        if (body['did'] != null && body['did'] != account.did) {
          throw const GuestIdentityException('node returned a different DID');
        }
        final renewed = GuestDeviceAccount(
          did: account.did,
          handle: (body['handle'] as String?) ?? account.handle,
          recoveryKey: account.recoveryKey,
          session: body['session'] as String?,
          sessionExpiresAt: body['sessionExpiresAt'] is String
              ? DateTime.parse(body['sessionExpiresAt'] as String)
              : null,
        );
        await _save(renewed, generation);
        return _sessionOf(body, renewed);
      } on GuestIdentityException catch (error) {
        // A consumed/expired nonce is a race with another tab: refetch.
        if (error.code != 'invalid_nonce' || attempt == nonceRetries) {
          rethrow;
        }
      }
    }
    throw StateError('unreachable');
  }

  Future<String> _fetchNonce(String did) async {
    final response = await _http.get(
      nodeUrl.replace(path: '/ident/nonce', queryParameters: {'did': did}),
    );
    final body = _decode(response, unknownDid: false);
    final nonce = body['nonce'];
    if (nonce is! String || nonce.isEmpty) {
      throw const GuestIdentityException('node returned no nonce');
    }
    return nonce;
  }

  Future<http.Response> _post(
    Uri url, {
    required Map<String, String> headers,
    required String body,
  }) async {
    RealtimeEndpointPolicy.originOf(url);
    final request = http.Request('POST', url)
      ..followRedirects = false
      ..headers.addAll(headers)
      ..body = body;
    return http.Response.fromStream(await _http.send(request));
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> body, {
    required bool unknownDid,
  }) async {
    final response = await _post(
      nodeUrl.replace(path: path),
      headers: {'Content-Type': 'application/json'},
      body: _jsonBody(body),
    );
    return _decode(response, unknownDid: unknownDid);
  }

  Map<String, dynamic> _decode(
    http.Response response, {
    required bool unknownDid,
  }) {
    Map<String, dynamic> decoded;
    try {
      final parsed = jsonDecode(response.body);
      decoded = parsed is Map<String, dynamic>
          ? parsed
          : const <String, dynamic>{};
    } on FormatException {
      decoded = const {};
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return decoded;
    }
    final error = decoded['error'];
    final code = error is Map && error['code'] is String
        ? error['code'] as String
        : 'error';
    final message = error is Map && error['message'] is String
        ? error['message'] as String
        : 'node error (${response.statusCode})';
    throw GuestIdentityException(
      message,
      code: code,
      statusCode: response.statusCode,
      unknownDid: unknownDid && code == 'not_found',
      body: decoded,
    );
  }

  GuestPlayerSession _sessionOf(
    Map<String, dynamic> body,
    GuestDeviceAccount account,
  ) => GuestPlayerSession(
    did: account.did,
    handle: account.handle,
    session: (body['session'] as String?) ?? '',
    sessionExpiresAt: body['sessionExpiresAt'] is String
        ? DateTime.parse(body['sessionExpiresAt'] as String)
        : clock().add(const Duration(days: 30)),
    // `accessJwt`/`pdsUrl` are the names the node sends; the
    // `pdsAccessJwt`/`url` spellings are accepted for other nodes.
    pdsUrl: _pdsUrlOf(body),
    pdsAccessJwt: (body['accessJwt'] ?? body['pdsAccessJwt']) as String?,
  );

  static Uri? _pdsUrlOf(Map<String, dynamic> body) {
    final raw = body['pdsUrl'] ?? body['url'];
    return raw is String ? Uri.tryParse(raw) : null;
  }

  static String _jsonBody(Map<String, dynamic> body) => jsonEncode(body);

  static DateTime _systemClock() => DateTime.now().toUtc();
}
