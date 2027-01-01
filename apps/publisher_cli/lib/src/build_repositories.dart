import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_oauth/devolve_oauth.dart' show OAuthLoopback;
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;

import 'auth.dart';
import 'context.dart';
import 'failure.dart';
import 'repository.dart';
import 'storage/cli_state.dart';

/// Retries the complete preview once, only after a size failure and a choice
/// from the user. A missing prompt is the noninteractive/explicit-target path.
Future<(ReleaseRepository, Json)> previewAtDestination(
  ReleaseRepository destination, {
  required Future<Json> Function(ReleaseRepository) upload,
  required Future<ReleaseRepository> Function(String) choose,
  required Uri suggestedPds,
  String? Function(String message, String? defaultPds)? prompt,
}) async {
  try {
    return (destination, await upload(destination));
  } on BlobLimitException catch (error) {
    if (prompt == null) rethrow;
    final suggestion = destination.pds.origin == suggestedPds.origin
        ? null
        : pdsLabel(suggestedPds);
    final answer = prompt(error.message, suggestion)?.trim();
    if (answer == null || (answer.isEmpty && suggestion == null)) rethrow;
    final address = answer.isEmpty ? suggestion! : answer;
    if (bundlePdsOrigin(address).origin == destination.pds.origin) {
      throw const PublishingException(
        'That PDS already rejected the bundle. Choose a different PDS with --upload-bundle-to.',
      );
    }
    final next = await choose(address);
    return (next, await upload(next));
  }
}

/// Selects upload credentials independently of the catalog owner's session.
class BuildRepositories {
  BuildRepositories(
    this.state,
    this.appview,
    this.client,
    this.open, {
    this.nonInteractive = false,
    IdentityResolver? resolver,
  }) : resolver = resolver ?? HttpIdentityResolver(httpClient: client);

  final CliState state;
  final bool nonInteractive;

  void _requireConsent() {
    if (nonInteractive) {
      throw const CliFailure.interaction(
        'Authorize the build account in an interactive preview first.',
      );
    }
  }

  final Uri appview;
  final http.Client client;
  final Future<void> Function(Uri) open;
  final IdentityResolver resolver;

  Future<ReleaseRepository> onPds(
    Uri target,
    ReleaseRepository catalog, {
    required Uri? linkedPds,
    required String Function() askAccount,
    String? account,
  }) async {
    if (account == null && target.origin == catalog.pds.origin) return catalog;
    if (account == null && target == linkedPds) {
      final linked = await instanceStorage(catalog.did);
      if (linked.pds.origin != target.origin) {
        throw PublishingException(
          'Requested ${target.origin}, but the storage account is on ${linked.pds.origin}. Check the storagePds setting.',
        );
      }
      return linked;
    }
    final saved = state.settings.account(catalog.did, target);
    final repo = await selectAccount(
      account ?? saved ?? askAccount(),
      catalog,
      expectedPds: target,
    );
    state.settings.rememberAccount(catalog.did, target, repo.did);
    return repo;
  }

  Future<ReleaseRepository> selectAccount(
    String target,
    ReleaseRepository catalog, {
    Uri? expectedPds,
  }) async {
    final identity = await resolver.resolve(target);
    final did = identity.did;
    if (expectedPds != null &&
        Uri.parse(identity.pds).origin != expectedPds.origin) {
      throw PublishingException(
        'Account $target is on ${identity.pds}. Choose an account on ${expectedPds.origin}.',
      );
    }
    if (!validDid(did)) {
      throw const PublishingException('Unsupported build repository DID.');
    }
    if (did == catalog.did) {
      if (expectedPds != null && catalog.pds.origin != expectedPds.origin) {
        throw const PublishingException(
          'The publisher account moved. Sign in again.',
        );
      }
      return catalog;
    }

    final store = SessionFile(
      File(
        '${state.credentials.path}.build-${hashSecret('${catalog.did}/$did')}',
      ),
      state.vault,
      grant: buildScope,
      expectedDid: did,
    );
    final auth = oauth(
      store,
      Uri.parse('http://127.0.0.1${OAuthLoopback.path}'),
      transport: client,
    );
    var manager = OAuthSessionManager(auth, sub: did);
    OAuthSession? session = await store.read();
    if (session != null &&
        Uri.parse(session.pds).origin != Uri.parse(identity.pds).origin) {
      session = null;
    }
    if (session != null) {
      try {
        session = await manager.getSession();
      } on OAuthSessionRevokedException {
        session = null;
      }
    }
    if (session == null) {
      _requireConsent();
      // Authorize the resolved DID so a handle change cannot redirect consent.
      session = await login(
        store,
        did,
        resolver: resolver,
        open: open,
        transport: client,
      );
      manager = OAuthSessionManager(auth, sub: did);
    }
    if (expectedPds != null &&
        Uri.parse(session.pds).origin != expectedPds.origin) {
      throw PublishingException(
        'The authorized account is on ${session.pds}. Expected ${expectedPds.origin}.',
      );
    }
    return ReleaseRepository(
      HubCredentials.delegated(did: did, pdsUrl: Uri.parse(session.pds)),
      client,
      PublisherTransport(
        client,
        manager,
        did,
        requiredScopes: buildScope.split(' '),
      ),
    );
  }

  String get _hostedKey =>
      'hosted/${state.credentials.uri.pathSegments.last}/${appview.origin}';

  Future<void> _saveHosted(String value) async {
    final encrypted = await state.vault.seal(_hostedKey, value);
    state.settings.hostedSession = encrypted;
  }

  /// Runs [action] with a sealed AppView web session (`pub_...`) for [owner],
  /// transparently reusing cached credentials or re-authorizing once on 401.
  Future<T> withAppViewSession<T>(
    String owner,
    Future<T> Function(String sessionToken) action, {
    String consentMessage =
        'Authorize the build account in an interactive preview first.',
    String invalidMessage = 'Invalid hosted-storage authorization.',
    String wrongAccountMessage =
        'Approve hosted storage with the account signed in to the CLI.',
    String incompleteMessage =
        'Hosted-storage authorization did not complete. Run preview again to approve the storage account.',
  }) async {
    final raw = state.settings.hostedSession;
    if (raw != null) {
      final link = object(jsonDecode(await state.vault.open(_hostedKey, raw)));
      if (link['did'] == owner &&
          link['origin'] == appview.origin &&
          link['purpose'] == 'publisher' &&
          link['session'] is String &&
          RegExp(
            r'^pub_[A-Za-z0-9_-]{43}$',
          ).hasMatch(link['session'] as String)) {
        try {
          return await action(link['session'] as String);
        } on PublishingException catch (error) {
          if (error.status != 401) rethrow;
        }
      }
    }
    if (nonInteractive) {
      throw CliFailure.interaction(consentMessage);
    }
    final session = await authorizeHostedPublishing(
      client: client,
      appview: appview,
      handle: owner,
      did: owner,
      open: open,
      invalidMessage: invalidMessage,
      wrongAccountMessage: wrongAccountMessage,
      incompleteMessage: incompleteMessage,
    );
    await _saveHosted(
      jsonEncode({
        'did': owner,
        'origin': appview.origin,
        'purpose': 'publisher',
        'session': session,
      }),
    );
    return action(session);
  }

  Future<ReleaseRepository> instanceStorage(String owner) => withAppViewSession(
    owner,
    (session) => hostedBuildRepository(client, appview, session),
  );

  /// Published records are public. Reading an earlier preview never provisions
  /// storage or needs an OAuth write grant for its build account.
  Future<ReleaseRepository?> forRead(
    String? did,
    ReleaseRepository catalog, {
    String? hostedPds,
  }) async {
    if (did == null || did == catalog.did) return null;
    if (!validDid(did)) {
      throw const PublishingException('Invalid preview repository DID.');
    }
    // A hosted AppView may use its own PLC directory. The origin on the
    // preview receipt came from the validated hosted-publisher response.
    final Uri pds;
    if (hostedPds != null) {
      pds = Uri.parse(hostedPds);
    } else {
      final identity = await resolver.resolve(did);
      if (identity.did != did) {
        throw const PublishingException('Unexpected preview repository DID.');
      }
      pds = Uri.parse(identity.pds);
    }
    return ReleaseRepository(
      HubCredentials.delegated(did: did, pdsUrl: pds),
      client,
      client,
    );
  }

  Future<void> logout() async {
    Object? failure;
    try {
      final raw = state.settings.hostedSession;
      if (raw != null) {
        final grant = object(
          jsonDecode(await state.vault.open(_hostedKey, raw)),
        );
        final token = grant['session'];
        if (grant['origin'] == appview.origin &&
            grant['purpose'] == 'publisher' &&
            token is String &&
            RegExp(r'^pub_[A-Za-z0-9_-]{43}$').hasMatch(token)) {
          final reply = await response(
            client,
            request(
              'DELETE',
              appview.resolve('/v1/publisher/session'),
              headers: {'authorization': 'Bearer $token'},
            ),
            max: 8192,
          ).timeout(const Duration(seconds: 10));
          if (reply.statusCode != 200 || decode(reply)?['ok'] != true)
            failure = true;
        }
      }
    } catch (_) {
      failure = true;
    }
    state.settings.forgetBuildAccounts();
    // The context lock serializes login, refresh and logout. Only handle files
    // for this context, which may hold grants for several build repositories.
    final sessionPath = RegExp(
      '${RegExp.escape(state.credentials.path)}\\.build-[0-9a-f]{64}\$',
    );
    final files = await state.credentials.parent
        .list(followLinks: false)
        .where(
          (entry) =>
              entry is File && sessionPath.matchAsPrefix(entry.path) != null,
        )
        .cast<File>()
        .toList();
    for (final file in files) {
      final store = SessionFile(file, state.vault, grant: buildScope);
      try {
        final session = await store.read();
        if (session != null) {
          await oauth(
            store,
            Uri.parse('http://127.0.0.1${OAuthLoopback.path}'),
            transport: client,
          ).revoke(session);
        }
      } catch (error) {
        failure = error;
      } finally {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {
          failure = true;
        }
      }
    }
    if (failure != null) {
      throw const PublishingException(
        'Signed out locally. Could not confirm revocation of every AppView and build account grant.',
      );
    }
  }
}
