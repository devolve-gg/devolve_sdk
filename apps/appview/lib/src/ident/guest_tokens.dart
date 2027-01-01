import '../credential_store.dart';
import 'credential_cipher.dart';
import 'guest_identity.dart' show GuestAccount, GuestAccountException, GuestIdentityApi;
import 'guest_repo.dart';

/// What one re-issue produced: fresh tokens for the browser, the rotated
/// refresh JWT to persist (encrypted by the caller), and — when the
/// password tier ran — the new password to persist in its place.
class GuestTokenReissue {
  const GuestTokenReissue({
    required this.tokens,
    required this.refreshToken,
    this.newPassword,
  });

  final GuestSessionTokens tokens;
  final String refreshToken;
  final String? newPassword;
}

/// Re-issues a guest its OWN PDS access token — the token-source ladder
/// verified against the reference PDS (`docs/guest_pds_access.md`):
///
/// 1. `refreshSession` with the stored refresh JWT (rotates both tokens);
/// 2. `createWorld` with the stored password;
/// 3. admin `updateAccountPassword` (basic `admin:<adminPassword>`) with a
///    fresh random password, then `createWorld` with it.
///
/// The node never signs as the player: the PDS issues every token, the
/// browser writes its own records with it. Failures of tier 1 and 2 are
/// expected over a guest's lifetime (refresh JWTs lapse) and fall through;
/// a failure of the last available tier surfaces as a [GuestRepoException].
class GuestTokenIssuer {
  GuestTokenIssuer({
    required GuestRepoWriter repo,
    required this.cipher,
    this.adminPassword,
    this.requireAppPassword = false,
    this.log,
  }) : _repo = repo; // ignore: prefer_initializing_formals

  static const _appPasswordName = 'devolve-guest';

  final GuestRepoWriter _repo;
  final CredentialCipher cipher;

  /// The PDS admin password (node.json `ident.serviceKey`): the last tier.
  final String? adminPassword;

  /// When true (production `https://`), refuses to fall back to master-password
  /// PDS tokens if `createAppPassword` fails.
  final bool requireAppPassword;
  final void Function(String message)? log;

  /// The PDS origin the tokens are for (what `pdsUrl` the client gets).
  Uri get pdsUrl => _repo.pdsUrl;

  /// The tokens [account] was created with — no PDS call needed at mint;
  /// null for a host that created the account without handing back tokens.
  static GuestTokenReissue? fromCreation(GuestAccount account) =>
      account.accessJwt == null || account.refreshJwt == null
          ? null
          : GuestTokenReissue(
              tokens: GuestSessionTokens(
                  accessJwt: account.accessJwt!,
                  refreshJwt: account.refreshJwt!,
                  did: account.did),
              refreshToken: account.refreshJwt!,
            );

  /// Exchanges a newly created guest account's master-password `accessJwt`
  /// for a scoped App-Password session so the browser and stored refresh token
  /// never hold full-account master privileges.
  Future<GuestTokenReissue?> exchangeCreationTokens(
    GuestAccount account,
  ) async {
    final masterAccess = account.accessJwt;
    if (masterAccess == null || masterAccess.isEmpty) {
      return fromCreation(account);
    }
    await _repo.revokeAppPassword(masterAccess, name: _appPasswordName);
    final appPassword = await _repo.createAppPassword(
      masterAccess,
      name: _appPasswordName,
    );
    if (appPassword != null) {
      try {
        final scoped = await _repo.createSession(
          handle: account.handle,
          password: appPassword,
          expectedDid: account.did,
        );
        return GuestTokenReissue(
          tokens: scoped,
          refreshToken: scoped.refreshJwt,
        );
      } on GuestRepoException catch (error) {
        if (requireAppPassword) rethrow;
        _log('scoped creation session failed for ${account.did}: $error');
      }
    } else if (requireAppPassword) {
      throw const GuestRepoException(
        'PDS did not issue a scoped app password for new guest account',
      );
    }
    return fromCreation(account);
  }

  Future<GuestTokenReissue> reissue(
    StoredGuestCredential credential, {
    void Function(String newPassword)? onPasswordReset,
    bool requireScoped = false,
  }) async {
    final did = credential.did, handle = credential.handle;
    if (credential.refreshToken.isNotEmpty) {
      try {
        final tokens = await _repo.refreshSession(
          did,
          refreshJwt: cipher.decrypt(
            did,
            credential.refreshToken,
            purpose: 'refresh_token',
          ),
        );
        return GuestTokenReissue(tokens: tokens, refreshToken: tokens.refreshJwt);
      } on GuestRepoException catch (error) {
        _log('refresh refused for $did ($error); trying the password');
      } on CredentialCipherException catch (error) {
        _log('stored refresh token undecryptable for $did ($error)');
      }
    }
    try {
      final tokens = await _createScopedSession(
        did: did,
        handle: handle,
        requireScoped: requireScoped,
        password: cipher.decrypt(did, credential.password, purpose: 'password'),
      );
      return GuestTokenReissue(tokens: tokens, refreshToken: tokens.refreshJwt);
    } on GuestRepoException catch (error) {
      _log('password session refused for $did ($error)');
    } on CredentialCipherException catch (error) {
      _log('stored password undecryptable for $did ($error)');
    }
    final admin = adminPassword;
    if (admin == null || admin.isEmpty) {
      throw const GuestAccountException(
          'no PDS admin password configured: cannot reset the guest password');
    }
    final fresh = GuestIdentityApi.generateSecret(28);
    await _repo.adminResetPassword(
        did: did, newPassword: fresh, adminPassword: admin);
    // Persist the reset password before calling createSession so a transient
    // failure cannot desynchronize SQLite custody from the PDS.
    onPasswordReset?.call(fresh);
    final tokens = await _createScopedSession(
      did: did,
      handle: handle,
      password: fresh,
      requireScoped: requireScoped,
    );
    return GuestTokenReissue(
        tokens: tokens, refreshToken: tokens.refreshJwt, newPassword: fresh);
  }

  Future<GuestSessionTokens> _createScopedSession({
    required String did,
    required String handle,
    required String password,
    required bool requireScoped,
  }) async {
    final master = await _repo.createSession(
      handle: handle,
      password: password,
      expectedDid: did,
    );
    await _repo.revokeAppPassword(master.accessJwt, name: _appPasswordName);
    final appPassword = await _repo.createAppPassword(
      master.accessJwt,
      name: _appPasswordName,
    );
    if (appPassword == null) {
      if (requireScoped || requireAppPassword) {
        throw const GuestRepoException(
          'PDS did not issue a scoped app password for guest session',
        );
      }
      return master;
    }
    try {
      return await _repo.createSession(
        handle: handle,
        password: appPassword,
        expectedDid: did,
      );
    } on GuestRepoException {
      if (requireScoped || requireAppPassword) rethrow;
      return master;
    }
  }

  void _log(String message) => log?.call(message);
}
