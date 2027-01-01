import 'dart:math';

import 'authority_store.dart';
import 'credential_store.dart';
import 'ident/credential_cipher.dart';
import 'ident/guest_identity.dart' show GuestAccount, GuestAccountHost;
import 'ident/guest_tokens.dart';

class GameAuthorityException implements Exception {
  const GameAuthorityException(this.status, this.code);
  final int status;
  final String code;
}

typedef _AuthorityAccount = ({String did, GuestAccount? created});
typedef AuthoritySession = ({String did, String accessJwt});

/// Credential custody for game authority accounts. Share one instance across
/// callers so concurrent creation and worker token rotation are coordinated.
class GameAuthorityAccounts {
  GameAuthorityAccounts({
    required this.store,
    required this.checkPolicy,
    this.guests,
    this.tokenIssuer,
    this.cipher,
    this.handleDomain = 'devolve.gg',
    this.verifyGameExists,
  });

  final AuthorityStore store;
  final Future<void> Function(String publisher, String gameUri) checkPolicy;
  final GuestAccountHost? guests;
  final GuestTokenIssuer? tokenIssuer;
  final CredentialCipher? cipher;
  final String handleDomain;
  final Future<bool> Function(String publisherDid, String gameTid)?
  verifyGameExists;

  static final _scopePattern = RegExp(
    r'^g/(did:(?:plc:[a-z2-7]{24}|web:[a-z0-9.-]{1,253}))/'
    '([234567abcdefghijklmnopqrstuvwxyz]{13}|[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?){2,})\$',
  );
  final _creating = <String, Future<_AuthorityAccount>>{};
  final _issuing = <String, Future<AuthoritySession>>{};
  final _random = Random.secure();

  Future<RegExpMatch> _checkScope(String scope) async {
    final match = _scopePattern.firstMatch(scope);
    if (match == null || match.group(2)!.length > 128) {
      throw const GameAuthorityException(400, 'invalid_scope');
    }
    final publisher = match.group(1)!;
    final gameUri = 'at://$publisher/gg.devolve.game.catalog/${match.group(2)}';
    await checkPolicy(publisher, gameUri);
    return match;
  }

  Future<String?> lookup(String scope) async {
    await _checkScope(scope);
    return store.authorityDidForScope(scope);
  }

  /// Ensures a binding and encrypted password exist without issuing a session.
  Future<String> ensureGameAuthority(String scope) async =>
      (await _ensure(scope, await _checkScope(scope))).did;

  Future<_AuthorityAccount> _ensure(String scope, RegExpMatch match) async {
    final did = store.authorityDidForScope(scope);
    if (did != null) return (did: did, created: null);
    return _creating.putIfAbsent(
      scope,
      () => _create(scope, match).whenComplete(() {
        _creating.remove(scope);
      }),
    );
  }

  Future<_AuthorityAccount> _create(String scope, RegExpMatch match) async {
    final host = guests;
    final credCipher = cipher;
    if (host == null || credCipher == null) {
      throw const GameAuthorityException(
        503,
        'authority_provisioning_disabled',
      );
    }
    final verify = verifyGameExists;
    if (verify != null && !await verify(match.group(1)!, match.group(2)!)) {
      throw const GameAuthorityException(404, 'game_not_found');
    }
    final suffix = List.generate(
      5,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final account = await host.createAccount('auth-$suffix.$handleDomain');
    // Bind before token exchange so a failed exchange can retry using the
    // same account. Only store a refresh token after session setup.
    final did = store.bindGameAuthority(
      scope: scope,
      did: account.did,
      credential: StoredGuestCredential(
        did: account.did,
        handle: account.handle,
        password: credCipher.encrypt(
          account.did,
          account.password,
          purpose: 'password',
        ),
        refreshToken: '',
        createdAt: DateTime.now().toUtc(),
      ),
    );
    return (did: did, created: did == account.did ? account : null);
  }

  Future<AuthoritySession> issueWorkerSession(String scope) async {
    final match = await _checkScope(scope);
    return _issuing.putIfAbsent(
      scope,
      () => _issue(scope, match).whenComplete(() {
        _issuing.remove(scope);
      }),
    );
  }

  Future<AuthoritySession> _issue(String scope, RegExpMatch match) async {
    final issuer = tokenIssuer;
    final credCipher = cipher;
    if (issuer == null || credCipher == null || guests == null) {
      throw const GameAuthorityException(
        503,
        'authority_provisioning_disabled',
      );
    }
    final account = await _ensure(scope, match);
    final cred = store.guestCredentialFor(account.did);
    if (cred == null) {
      throw const GameAuthorityException(500, 'missing_authority_credential');
    }
    final created = account.created;
    late final String accessJwt;
    late final String refreshToken;
    var password = cred.password;
    if (created != null) {
      final exchanged = await issuer.exchangeCreationTokens(created);
      accessJwt = exchanged?.tokens.accessJwt ?? created.accessJwt ?? '';
      if (accessJwt.isEmpty) {
        throw const GameAuthorityException(502, 'pds_missing_access_jwt');
      }
      refreshToken = exchanged?.refreshToken ?? created.refreshJwt ?? '';
    } else {
      final reissued = await issuer.reissue(
        cred,
        onPasswordReset: (newPassword) {
          password = credCipher.encrypt(
            cred.did,
            newPassword,
            purpose: 'password',
          );
          store.upsertGuestCredential(
            StoredGuestCredential(
              did: cred.did,
              handle: cred.handle,
              password: password,
              refreshToken: cred.refreshToken,
              createdAt: cred.createdAt,
            ),
          );
        },
      );
      accessJwt = reissued.tokens.accessJwt;
      refreshToken = reissued.refreshToken;
    }
    store.upsertGuestCredential(
      StoredGuestCredential(
        did: cred.did,
        handle: cred.handle,
        password: password,
        refreshToken: refreshToken.isEmpty
            ? cred.refreshToken
            : credCipher.encrypt(
                cred.did,
                refreshToken,
                purpose: 'refresh_token',
              ),
        createdAt: cred.createdAt,
      ),
    );
    return (did: cred.did, accessJwt: accessJwt);
  }
}
