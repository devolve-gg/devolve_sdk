import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth_client/atproto_oauth_client.dart';
import 'package:atproto_oauth_client/http_utils.dart' show readBoundedStream;
import 'package:devolve_oauth/devolve_oauth.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import 'package:devolve_publishing/devolve_publishing.dart' as publishing;

import 'worker_http_service.dart';
import 'authority_store.dart';
import 'authority_records.dart';
import 'game_authority_accounts.dart';
import 'ident/credential_cipher.dart';
import 'ident/guest_identity.dart';
import 'ident/guest_repo.dart';
import 'ident/guest_tokens.dart';
import 'node_environment.dart';
import 'policy_store.dart';
import 'worker_internal_api.dart';

/// Runs only the authenticated authority endpoint. The directory, OAuth
/// clients and publisher identity store are never initialized in this process.
Future<void> runAuthorityService(Map<String, String> environment) async {
  final env = loadAuthorityEnvironment(environment);
  String requiredValue(String name) {
    final value = env[name]?.trim();
    if (value == null || value.isEmpty) throw FormatException('Set $name.');
    return value;
  }

  final local = env['AUTHORITY_ALLOW_PRIVATE_NETWORK'] == 'true';
  final pds = Uri.parse(requiredValue('AUTHORITY_PDS_URL'));
  final policy = Uri.parse(requiredValue('AUTHORITY_MODERATION_URL'));
  for (final origin in [pds, policy]) {
    if (origin.host.isEmpty ||
        origin.userInfo.isNotEmpty ||
        origin.hasQuery ||
        origin.hasFragment ||
        !['', '/'].contains(origin.path) ||
        !(origin.scheme == 'https' || (local && origin.scheme == 'http'))) {
      throw const FormatException(
        'Invalid authority PDS or moderation origin.',
      );
    }
  }
  final moderationToken = requiredValue('AUTHORITY_MODERATION_TOKEN');
  final adminPassword = requiredValue('PDS_ADMIN_PASSWORD');
  final domain = requiredValue('AUTHORITY_HANDLE_DOMAIN');
  final directory = Directory(requiredValue('AUTHORITY_DATA_DIR'));
  final workers = parseWorkerInternalTokens(env, isProduction: !local);
  if (workers.isEmpty) {
    throw const FormatException('Set WORKER_INTERNAL_TOKENS.');
  }
  final httpScopes = parseWorkerHttpScopes(env['WORKER_HTTP_SCOPES'], workers);
  if (httpScopes.isNotEmpty && workers.containsValue(moderationToken)) {
    throw const FormatException(
      'Use separate worker and moderation tokens for HTTP.',
    );
  }
  final publisherToken = env['PUBLISHER_AUTHORITY_TOKEN'];
  if (publisherToken != null &&
      (publisherToken.length < 32 ||
          workers.containsValue(publisherToken) ||
          publisherToken == moderationToken)) {
    throw const FormatException(
      'Use a separate publisher authority token of at least 32 characters.',
    );
  }
  final operatorToken = env['OPERATOR_AUTHORITY_TOKEN'];
  if (operatorToken != null &&
      (operatorToken.trim().length < 32 ||
          operatorToken.trim() != operatorToken ||
          workers.containsValue(operatorToken) ||
          operatorToken == moderationToken ||
          operatorToken == publisherToken)) {
    throw const FormatException(
      'Set a separate OPERATOR_AUTHORITY_TOKEN of at least 32 characters.',
    );
  }
  final cipher = authorityCipher(env);
  final port = int.parse(env['AUTHORITY_PORT'] ?? '8787');
  final address = env['AUTHORITY_ADDRESS'] ?? '127.0.0.1';

  final publicHttp = local ? IOClient() : SafeHttpClient(allowRedirects: false);
  final internalHttp = http.Client();
  final resolver = NodeAtprotoResolver(
    entrywayUrl: '', // Only DIDs are accepted.
    plcDirectoryUrl: env['AUTHORITY_PLC_DIRECTORY'] ?? 'https://plc.directory',
    httpClient: publicHttp,
    allowPrivateNetwork: local,
  );
  // A short cache lets concurrent joins share a validated policy snapshot.
  Future<Map<String, Set<String>>>? snapshot;
  var expires = DateTime.fromMillisecondsSinceEpoch(0);
  Future<Map<String, Set<String>>> fetchPolicy() async {
    final req =
        http.Request('GET', policy.resolve('/internal/worker/moderation'))
          ..followRedirects = false
          ..headers['Authorization'] = 'Bearer $moderationToken';
    final res = await internalHttp
        .send(req)
        .timeout(const Duration(seconds: 5));
    final bytes = await readBoundedStream(
      res.stream,
      maxBytes: 512 * 1024,
      timeout: const Duration(seconds: 5),
    );
    if (res.statusCode != 200) {
      throw const FormatException('Policy unavailable');
    }
    final data = jsonDecode(utf8.decode(bytes)) as Map;
    return {
      for (final key in ['blockedDids', 'blockedGames', 'approvedDidWeb'])
        key: (data[key] as List).cast<String>().toSet(),
    };
  }

  Future<void> checkPolicy(String publisher, String game) async {
    if (!DateTime.now().isBefore(expires)) {
      snapshot = fetchPolicy();
      expires = DateTime.now().add(const Duration(seconds: 5));
    }
    final Map<String, Set<String>> rules;
    try {
      rules = await snapshot!;
    } catch (_) {
      throw const GameAuthorityException(503, 'policy_unavailable');
    }
    if (rules['blockedDids']!.contains(publisher)) {
      throw const GameAuthorityException(403, 'publisher_blocked');
    }
    if (rules['blockedGames']!.contains(game)) {
      throw const GameAuthorityException(403, 'game_blocked');
    }
    if (publisher.startsWith('did:web:') &&
        !rules['approvedDidWeb']!.contains(publisher)) {
      throw const GameAuthorityException(403, 'did_web_unapproved');
    }
  }

  Future<bool> gameExists(String did, String tid) async {
    const collection = 'gg.devolve.game.catalog';
    try {
      final identity = await resolver
          .resolve(did)
          .timeout(const Duration(seconds: 15));
      final uri = Uri.parse(identity.pds)
          .resolve('/xrpc/com.atproto.repo.getRecord')
          .replace(
            queryParameters: {
              'repo': did,
              'collection': collection,
              'rkey': tid,
            },
          );
      final res = await publicHttp
          .get(uri)
          .timeout(const Duration(seconds: 15));
      final data = jsonDecode(res.body);
      if ((res.statusCode == 400 || res.statusCode == 404) &&
          data is Map &&
          data['error'] == 'RecordNotFound') {
        return false;
      }
      if (res.statusCode == 200 &&
          data is Map &&
          data['uri'] == 'at://$did/$collection/$tid' &&
          data['value'] is Map &&
          data['value'][r'$type'] == collection) {
        return true;
      }
    } catch (_) {
      // Resolution failures and malformed responses are retryable.
    }
    throw const GameAuthorityException(503, 'catalog_unavailable');
  }

  await directory.create(recursive: true);
  // PDS account creation is external to SQLite's transaction. Keep a
  // single provisioning process on this volume, including across restarts.
  Future<void> runWithStore() async {
    final store = AuthorityStore.open('${directory.path}/authority.db');
    final host = HttpGuestAccountHost(pdsUrl: pds, serviceKey: adminPassword);
    final repo = GuestRepoWriter(pdsUrl: pds);
    try {
      final accounts = GameAuthorityAccounts(
        store: store,
        guests: host,
        checkPolicy: checkPolicy,
        verifyGameExists: gameExists,
        cipher: cipher,
        handleDomain: domain,
        tokenIssuer: GuestTokenIssuer(
          repo: repo,
          cipher: cipher,
          adminPassword: adminPassword,
          requireAppPassword: true,
        ),
      );
      final api = WorkerInternalApi.withAuthorities(
        authorities: accounts,
        writer: AuthorityRecordWriter(accounts, pds, internalHttp),
        workerTokens: workers,
        httpScopes: httpScopes,
        operatorToken: operatorToken,
        publisherToken: publisherToken,
        workerHttp: WorkerHttpService(store, cipher, (did, game) async {
          await checkPolicy(
            did,
            'at://$did/${publishing.catalogCollection}/$game',
          );
          final origins = <String, Uri>{};
          return publishing.publishedWorkerHttpGrants(did, game, (
            repo,
            collection,
            key,
          ) async {
            if (!origins.containsKey(repo)) {
              final identity = await resolver
                  .resolve(repo)
                  .timeout(const Duration(seconds: 5));
              origins[repo] = Uri.parse(identity.pds);
            }
            final uri = origins[repo]!
                .resolve('/xrpc/com.atproto.repo.getRecord')
                .replace(
                  queryParameters: {
                    'repo': repo,
                    'collection': collection,
                    'rkey': key,
                  },
                );
            return publishing.readJson(publicHttp, uri);
          });
        }),
      );
      await serveInternalApi('authority', api, address, port);
    } finally {
      store.close();
      publicHttp.close();
      internalHttp.close();
      await host.close();
      await repo.close();
    }
  }

  final lock = File(
    '${directory.path}/authority.lock',
  ).openSync(mode: FileMode.append);
  try {
    lock.lockSync();
    await runWithStore();
  } finally {
    lock.closeSync();
  }
}

CredentialCipher authorityCipher(Map<String, String> env) =>
    CredentialCipher.fromEnvironment(
      environment: {
        'DEVOLVE_CREDENTIALS_KEY': env['AUTHORITY_CREDENTIALS_KEY'] ?? '',
      },
    );

Future<void> runModerationService(Map<String, String> environment) async {
  final env = loadRuntimeEnvironment(environment);
  final workers = parseWorkerInternalTokens(env, isProduction: true);
  final path = env['MODERATION_DB'];
  if (workers.isEmpty || path == null || path.isEmpty) {
    throw const FormatException(
      'Set MODERATION_DB and WORKER_INTERNAL_TOKENS.',
    );
  }
  final store = PolicyReader.open(path);
  try {
    await serveInternalApi(
      'moderation',
      WorkerInternalApi(store: store, workerTokens: workers),
      env['MODERATION_ADDRESS'] ?? '127.0.0.1',
      int.parse(env['MODERATION_PORT'] ?? '8787'),
    );
  } finally {
    store.close();
  }
}

Future<void> serveInternalApi(
  String name,
  WorkerInternalApi api,
  String address,
  int port,
) async {
  final server = await HttpServer.bind(address, port);
  stdout.writeln('devolve-$name listening on $address:${server.port}');
  final term = ProcessSignal.sigterm.watch().listen((_) => server.close());
  final interrupt = ProcessSignal.sigint.watch().listen((_) => server.close());
  final pending = <Future<void>>{};
  Future<void> serve(HttpRequest request) async {
    try {
      if (request.method == 'GET' && request.uri.path == '/health') {
        request.response.write('ok');
      } else if (!await api.handle(request)) {
        request.response.statusCode = 404;
      } else {
        return;
      }
    } catch (_) {
      request.response.statusCode = 503;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': '${name}_unavailable'}));
    }
    await request.response.close();
  }

  try {
    await for (final request in server) {
      final task = serve(request).catchError((Object _) {});
      pending.add(task);
      task.whenComplete(() => pending.remove(task));
    }
  } finally {
    await Future.wait(pending);
    await term.cancel();
    await interrupt.cancel();
  }
}
