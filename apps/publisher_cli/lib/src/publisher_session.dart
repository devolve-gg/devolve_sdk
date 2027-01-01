import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_oauth/devolve_oauth.dart' show OAuthLoopback;
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;

import 'auth.dart' as auth;
import 'build_repositories.dart';
import 'capture_store.dart';
import 'context.dart';
import 'failure.dart';
import 'repository.dart';
import 'storage/cli_state.dart';
import 'storage/draft_store.dart';
import 'storage/project_store.dart';
import 'storage/release_store.dart';

/// A single locked installation. Authentication and refresh share the same
/// session store, and the lock is always released before screenshot capture.
final class PublisherSession {
  PublisherSession._(
    this.context,
    this.client,
    this._state,
    this._open, {
    required bool nonInteractive,
  }) : builds = BuildRepositories(
         _state,
         context.appview,
         client,
         _open,
         nonInteractive: nonInteractive,
       ),
       _store = auth.SessionFile(_state.credentials, _state.vault);

  final Context context;
  final http.Client client;
  final CliState _state;
  final Future<void> Function(Uri) _open;
  final auth.SessionFile _store;
  final BuildRepositories builds;
  ProjectStore get projects => _state.projects;
  DraftStore get drafts => _state.drafts;
  ReleaseStore get releases => _state.releases;

  /// Builds have no game ID. Only an actual catalog record or a successful
  /// publication can establish that a build belonged to a game.
  void observe(ReleaseRepository repo, String game, Json row) {
    final value = object(row['value']);
    final build = value['build'];
    final version = value['version'];
    if (row['uri'] != repo.uri(catalogCollection, game) ||
        value['playUrl'] !=
            gameUrl(context.gateway, 'g', repo.did, game).toString() ||
        build is! Json ||
        parseBuildUri(build['uri']) == null ||
        !validRecordCid(build['cid']) ||
        (version != null && (version is! String || version.length > 32)))
      return;
    releases.remember(
      repo.did,
      game,
      row['cid'] as String,
      build,
      version as String?,
    );
  }

  Future<Json?> currentListing(ReleaseRepository repo, String game) async {
    final row = await repo.read(catalogCollection, game);
    if (row != null) observe(repo, game, row);
    return row;
  }

  void recordPublication(ReleaseRepository repo, Json result) {
    try {
      releases.remember(
        repo.did,
        result['game'] as String,
        result['cid'] as String,
        object(result['ref']),
        result['version'] as String?,
      );
    } catch (_) {
      // Do not tell automation a committed repository write failed.
      result['historyWarning'] =
          'Published, but local history could not be saved. Run devolve releases to sync the current listing.';
    }
  }

  late final _oauth = auth.oauth(
    _store,
    Uri.parse('http://127.0.0.1' + OAuthLoopback.path),
    transport: client,
  );

  static Future<Json> use(
    Context context,
    http.Client client,
    Future<Json> Function(PublisherSession) action, {
    required Future<void> Function(Uri) open,
    required bool nonInteractive,
  }) async {
    final state = await CliState.open(context);
    try {
      try {
        await CaptureStore.expire(context.home);
      } on FileSystemException {
        // Cache maintenance must not interrupt publishing.
      }
      return await action(
        PublisherSession._(
          context,
          client,
          state,
          open,
          nonInteractive: nonInteractive,
        ),
      );
    } finally {
      state.close();
    }
  }

  Future<Json> signIn(
    String? handle, {
    required bool reuse,
    required String? Function() askHandle,
  }) async {
    OAuthSession? saved;
    try {
      saved = await _store.read();
    } on StateError {
      // Stale session grant or clientId — let `devolve login` replace it.
      await _store.file.delete();
      saved = null;
    }
    if (saved != null) {
      if (reuse && handle == null) return auth.identity(saved);
      throw const CliFailure(
        'state',
        'Run devolve logout before switching accounts.',
      );
    }
    final account = (handle ?? askHandle())?.trim();
    if (account == null || account.isEmpty) {
      throw const CliFailure(
        'invalid_input',
        'Enter an AT Protocol handle to sign in.',
      );
    }
    return auth.identity(
      await auth.login(_store, account, transport: client, open: _open),
    );
  }

  Future<Json> signOut() async {
    var failed = false;
    try {
      final saved = await _store.read();
      if (saved != null)
        await _oauth.revoke(saved).timeout(const Duration(seconds: 15));
    } catch (_) {
      failed = true;
    }
    try {
      if (await _store.file.exists()) await _store.file.delete();
    } catch (_) {
      failed = true;
    }
    try {
      await builds.logout();
    } catch (_) {
      failed = true;
    }
    if (failed)
      throw const CliFailure(
        'auth_failed',
        'Could not confirm all local cleanup and remote revocations. Check your account grants.',
      );
    return {'signedOut': true};
  }

  Future<String> savedOwner() async {
    final did = (await _store.inspect())?.session.sub;
    if (did == null || !validDid(did)) {
      throw const CliFailure('auth_required', 'Run devolve login first.');
    }
    return did;
  }

  Future<ReleaseRepository> repository() async {
    final saved = await _store.read();
    if (saved == null)
      throw const CliFailure('auth_required', 'Run devolve login first.');
    final manager = OAuthSessionManager(_oauth, sub: saved.sub);
    final active = await manager.getSession();
    if (!validDid(active.sub)) {
      throw const CliFailure(
        'auth_failed',
        'This gateway does not support the publisher’s DID.',
      );
    }
    return ReleaseRepository(
      HubCredentials.delegated(did: active.sub, pdsUrl: Uri.parse(active.pds)),
      client,
      PublisherTransport(
        client,
        manager,
        active.sub,
        requiredScopes: auth.scope.split(' '),
      ),
    );
  }

  Future<ReleasePublisher> forPreview(
    ReleaseRepository repo,
    SavedPreview preview,
  ) async {
    final storage = await builds.forRead(
      preview.buildDid,
      repo,
      hostedPds: preview.hostedPds,
    );
    return publisher(repo, storage);
  }

  ReleasePublisher publisher(
    ReleaseRepository repo, [
    ReleaseRepository? buildRepo,
  ]) => ReleasePublisher(
    repo,
    gateway: context.gateway,
    client: client,
    buildRepo: buildRepo,
  );
}
