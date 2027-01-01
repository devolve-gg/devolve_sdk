import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:pub_semver/pub_semver.dart';

import '../context.dart';
import '../failure.dart';
import '../updates/install.dart';
import '../updates/trust.dart';
import '../version.dart';
import 'command.dart';

final class UpdateCommand extends CliCommand {
  UpdateCommand(CliRuntime runtime)
    : super(
        runtime,
        'update',
        'Install a newer signed CLI from the selected publisher.',
      ) {
    argParser.addFlag(
      'check',
      negatable: false,
      help: 'Check for updates without installing.',
    );
  }

  @override
  Future<Json> execute() async {
    final install = !options.flag('check');
    if (install &&
        (updateKey.isEmpty ||
            !const bool.fromEnvironment('dart.vm.product') ||
            path.basename(Platform.resolvedExecutable) != binaryName)) {
      throw const CliFailure(
        'update_disabled',
        'Self-update requires a packaged devolve executable with a pinned root key. Use update --check or install a trusted release.',
      );
    }
    final result = await checkUpdate(client, (await context).publisher);
    if (!install || result['updateAvailable'] != true) return result;
    final zip = await response(
      client,
      request('GET', Uri.parse(result['download'])),
      max: 64 * 1024 * 1024,
      timeout: const Duration(minutes: 2),
    );
    if (zip.statusCode != 200) {
      throw CliFailure(
        'network',
        'CLI download failed (HTTP ${zip.statusCode}).',
      );
    }
    return {
      ...result,
      ...await installRelease(
        zip.bodyBytes,
        result,
        File(Platform.resolvedExecutable),
      ),
    };
  }
}

Future<Json> checkUpdate(
  http.Client client,
  Uri publisher, {
  String key = updateKey,
  Directory? stateDirectory,
}) async {
  final url = publisher.resolve('/agents/publish/downloads.json');
  ReleaseKeys? authorization;
  if (key.isNotEmpty) {
    Future<List<int>> fetch(String name) async {
      final result = await response(
        client,
        request('GET', url.resolve(name)),
        max: 4096,
      );
      if (result.statusCode != 200) {
        throw const CliFailure(
          'update_signature',
          'Missing release key authorization.',
        );
      }
      return result.bodyBytes;
    }

    authorization = await ReleaseKeys.verify(
      key,
      await fetch('release-keys.json'),
      await fetch('release-keys.json.sig'),
    );
    await authorization.remember(
      stateDirectory ?? Directory(path.join(Context.configHome, 'update-keys')),
    );
  }
  final reply = await response(client, request('GET', url), max: 64 * 1024);
  if (reply.statusCode != 200) {
    throw CliFailure(
      'network',
      'Could not fetch the CLI download manifest (HTTP ${reply.statusCode}).',
    );
  }
  if (authorization != null) {
    final signature = await response(
      client,
      request('GET', url.resolve('downloads.json.sig')),
      max: 1024,
    );
    if (signature.statusCode != 200) {
      throw const CliFailure(
        'update_signature',
        'Missing CLI release signature.',
      );
    }
    await authorization.verifyDownload(reply.bodyBytes, signature.bodyBytes);
  }
  final entry = decode(reply)?[cliTarget];
  if (entry is! Json || entry['version'] == null) {
    throw CliFailure(
      'update_unavailable',
      'The publisher has no versioned download for $cliTarget.',
    );
  }
  final file = 'devolve-$cliTarget.zip';
  final latest = entry['version'];
  final hash = entry['sha256'];
  if (entry['format'] != 1 ||
      entry['file'] != file ||
      hash is! String ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash) ||
      latest is! String ||
      latest.length > 100 ||
      (key.isNotEmpty &&
          (entry['updateKey'] != key || entry['revision'] is! String))) {
    throw const FormatException('Invalid CLI download metadata.');
  }
  // Build metadata does not affect SemVer precedence.
  Version precedence(String text) {
    Version.parse(text);
    return Version.parse(text.split('+').first);
  }

  final available = precedence(latest) > precedence(cliVersion);
  return {
    'current': cliVersion,
    'latest': latest,
    'target': cliTarget,
    'verified': authorization != null,
    if (authorization != null) 'keyVersion': authorization.version,
    'updateAvailable': available,
    if (available) ...{
      'download': url.resolve(file).toString(),
      'sha256': hash,
      if (key.isNotEmpty) 'revision': entry['revision'],
    },
  };
}
