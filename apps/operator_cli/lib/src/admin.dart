import 'dart:io';

import 'package:devolve_credentials/devolve_credentials.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import 'operator_context.dart';
import 'operator_auth.dart';

class Admin {
  Admin(this.context, this.client, {CredentialVault? vault})
    : auth = OperatorAuth(context, client, vault: vault);
  final OperatorContext context;
  final http.Client client;
  final OperatorAuth auth;

  Future<Json> _operatorRequest(
    Uri url, {
    required String method,
    Json? body,
  }) async {
    final token = await auth.currentToken();
    final reply = await response(
      client,
      request(
        method,
        url,
        headers: {'authorization': 'Bearer $token'},
        body: body,
      ),
    );
    if (reply.statusCode == 401) {
      await auth.forget(token);
      throw const PublishingException(
        'Operator session expired or revoked. Run devolve-operator login again.',
      );
    }
    final result = decode(reply);
    if (reply.statusCode < 200 || reply.statusCode >= 300 || result == null) {
      final error = result?['error'];
      final detail = error is Json ? error['message'] : null;
      throw PublishingException(
        'Operator request failed (HTTP ${reply.statusCode}).${detail is String ? ' $detail' : ''}',
      );
    }
    return result;
  }

  Future<Json> workerHttp(Json command) => _operatorRequest(
    context.node.resolve('/operator/worker-http'),
    method: 'POST',
    body: command,
  );

  Future<Json> moderationList({String? kind}) => _operatorRequest(
    context.node
        .resolve('/operator/moderation')
        .replace(queryParameters: {if (kind != null) 'kind': kind}),
    method: 'GET',
  );

  Future<Json> moderationBlock({
    required String kind,
    required String target,
    String? note,
  }) => _operatorRequest(
    context.node.resolve('/operator/moderation'),
    method: 'POST',
    body: {'kind': kind, 'target': target, if (note != null) 'note': note},
  );

  Future<Json> moderationUnblock({
    required String kind,
    required String target,
  }) => _operatorRequest(
    context.node
        .resolve('/operator/moderation')
        .replace(queryParameters: {'kind': kind, 'target': target}),
    method: 'DELETE',
  );

  Future<Json> didWebList() => _operatorRequest(
    context.node
        .resolve('/operator/moderation')
        .replace(queryParameters: const {'kind': 'allow_did_web'}),
    method: 'GET',
  );

  Future<Json> didWebAllow(String did, {String? note}) => _operatorRequest(
    context.node.resolve('/operator/moderation'),
    method: 'POST',
    body: {
      'kind': 'allow_did_web',
      'target': did,
      if (note != null) 'note': note,
    },
  );

  Future<Json> didWebRevoke(String did) => _operatorRequest(
    context.node
        .resolve('/operator/moderation')
        .replace(queryParameters: {'kind': 'allow_did_web', 'target': did}),
    method: 'DELETE',
  );

  Future<Json> health() async {
    final warnings = <String>[];
    final checks = await Future.wait(
      context.origins.entries.where((target) => target.key != 'publisher').map((
        target,
      ) async {
        final label = {'service': target.key, 'origin': target.value.origin};
        try {
          final details = switch (target.key) {
            'gateway' => await hostServices(client, context.gateway, []),
            'executor' => await readJson(
              client,
              target.value.resolve('/health'),
            ),
            'node' => await readJson(
              client,
              target.value.resolve('/v1/games?limit=1'),
            ),
            'pds' => await readJson(
              client,
              target.value.resolve('/xrpc/com.atproto.server.describeServer'),
            ),
            _ => null,
          };
          String? serviceWarning;
          if (target.key == 'executor' &&
              details?['requirePlayTicket'] == false) {
            serviceWarning =
                'Executor ${target.value.origin} has requirePlayTicket=false '
                '(REALTIME_REQUIRE_PLAY_TICKET=false); unauthenticated players '
                'can wake and join worlds without a play ticket.';
            warnings.add(serviceWarning);
          }
          return {
            ...label,
            'ok': true,
            if ({'gateway', 'executor'}.contains(target.key)) ...?details,
            if (serviceWarning != null) 'warning': serviceWarning,
          };
        } catch (error) {
          return {...label, 'ok': false, 'error': message(error)};
        }
      }),
    );
    return {
      'ok': checks.every((row) => row['ok'] == true),
      'services': checks,
      if (warnings.isNotEmpty) 'warnings': warnings,
      'unconfigured': [
        'node',
        'pds',
        'executor',
      ].where((name) => !context.origins.containsKey(name)).toList(),
    };
  }

  Future<Json> inspect(String input) async {
    final uri = Uri.tryParse(input);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.origin != context.gateway.origin) {
      throw const PublishingException(
        'This URL belongs to a different Devolve gateway.',
      );
    }
    final match = RegExp(
      '^/g/([^/]+)/($gameKeyPatternSource)/(?:at/([a-f0-9]{32})/)?\$',
    ).firstMatch(uri.path);
    if (match == null || !isGameKey(match[2]!)) {
      throw const PublishingException(
        'Supply a stable or retained Devolve play URL.',
      );
    }
    final actor = match[1]!, game = match[2]!, retained = match[3];
    final did = actor.startsWith('did:') ? actor : 'did:plc:$actor';
    final stable = gameUrl(context.gateway, 'g', did, game);
    final play = retained == null ? stable : stable.resolve('at/$retained/');
    final release = (await readJson(client, play.resolve('release.json')))!;
    final key =
        (release['build'] as Json?)?['uri']?.toString().split('/').last ??
        retained;
    if (key == null || !buildKey.hasMatch(key)) {
      throw const PublishingException(
        'This gateway must be updated to report the release address.',
      );
    }
    final retainedUrl = stable.resolve('at/$key/');
    final archive =
        retained != null ||
        await readJson(
              client,
              retainedUrl.resolve('release.json'),
              missing: true,
            ) !=
            null;
    Json? report;
    if (release.containsKey('worker')) {
      try {
        final preview = gameUrl(
          context.gateway,
          'b',
          did,
          key,
        ).resolve('preview/$game/');
        report = await readiness(client, preview, release['cid'] as String);
      } catch (error) {
        report = {'unavailable': message(error)};
      }
    }
    return {
      'game': game,
      'publisher': did,
      'playUrl': play.toString(),
      'release': key,
      'cid': release['cid'],
      'assets': release['assets'],
      'files': (release['files'] as List).length,
      'services': release['services'],
      'worker': release['worker'],
      'readiness': report,
      'retained': archive,
      if (archive) 'retainedUrl': retainedUrl.toString(),
    };
  }

  Future<Json> backups() async {
    final specs = context.config['backups'] as Json? ?? const {};
    final checks = <String, Json>{};
    for (final component in ['node', 'gateway', 'pds']) {
      final config = specs[component] as Json?;
      if (config == null) {
        checks[component] = {'status': 'unconfigured'};
        continue;
      }
      final file = config['path'] as String;
      if (!path.isAbsolute(file)) {
        throw PublishingException(
          'Use an absolute backup path for $component.',
        );
      }
      checks[component] = {
        'path': file,
        ...await _backupFile(file, verify: component != 'pds'),
        'lastVerifiedRestore': config['lastVerifiedRestore'],
      };
    }
    return {
      'ok': checks.values.every((item) => item['status'] == 'available'),
      'backups': checks,
    };
  }
}

Future<Json> _backupFile(String name, {required bool verify}) async {
  try {
    final info = await File(name).stat();
    if (info.type != FileSystemEntityType.file || info.size == 0) {
      throw const PublishingException('The backup file is empty or missing.');
    }
    if (verify) {
      final db = sqlite3.open(name, mode: OpenMode.readOnly);
      try {
        db.execute('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON');
        final result = db.select('PRAGMA quick_check');
        if (result.length != 1 || result.single['quick_check'] != 'ok') {
          throw const PublishingException('SQLite quick_check failed.');
        }
      } finally {
        db.dispose();
      }
    }
    return {
      'status': 'available',
      'bytes': info.size,
      'modifiedAt': info.modified.toUtc().toIso8601String(),
      'check': verify ? 'sqlite-quick-check' : 'file-present',
    };
  } catch (error) {
    return {'status': 'unavailable', 'error': message(error)};
  }
}
