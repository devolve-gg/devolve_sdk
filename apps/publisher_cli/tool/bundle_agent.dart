import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:pub_semver/pub_semver.dart';

import '../lib/src/default_host.dart';
import '../lib/src/version.dart';
import '../lib/src/updates/trust.dart';
import '../../../tool/compile_js.dart' show dartCommand;

Future<String> _revision(Directory root) async {
  try {
    final result = await Process.run('git', [
      'rev-parse',
      'HEAD',
    ], workingDirectory: root.path);
    final revision = result.stdout.toString().trim();
    if (result.exitCode == 0 &&
        RegExp(r'^[0-9a-f]{40,64}$').hasMatch(revision)) {
      return revision;
    }
  } on ProcessException {
    // Source archives can be packaged without a Git checkout.
  }
  return 'unknown';
}

Map<String, dynamic> archiveMetadata(List<int> bytes, String target) {
  final archive = ZipDecoder().decodeBytes(bytes);
  final info = archive.findFile('release.json');
  // Existing ZIPs can still be distributed, but have no verifiable version.
  if (info == null) return {};
  if (info.size > 1024)
    throw FormatException('Invalid release metadata for $target.');
  final data = jsonDecode(utf8.decode(info.content));
  if (data is! Map ||
      data['format'] != 1 ||
      data['target'] != target ||
      data['version'] is! String ||
      data['revision'] is! String ||
      !RegExp(
        r'^(unknown|[0-9a-f]{40,64})$',
      ).hasMatch(data['revision'] as String)) {
    throw FormatException('Invalid release metadata for $target.');
  }
  return {
    'format': 1,
    'version': Version.parse(data['version'] as String).toString(),
    'revision': data['revision'],
    'updateKey': ?data['updateKey'],
  };
}

String _origin(String setting, String fallback) {
  final input = Uri.parse(Platform.environment[setting] ?? fallback);
  if (input.scheme != 'https' ||
      input.host.isEmpty ||
      input.userInfo.isNotEmpty ||
      input.hasQuery ||
      input.hasFragment ||
      (input.path.isNotEmpty && input.path != '/')) {
    throw ArgumentError('Configure an HTTPS origin for $setting.');
  }
  return input.origin;
}

Future<void> main(List<String> args) async {
  final options = ArgParser()
    ..addOption('target', allowed: targets)
    ..addFlag('sign-macos', negatable: false)
    ..addOption('output', defaultsTo: '../site/dist/agents/publish')
    ..addOption('prebuilt', defaultsTo: '../site/agent-downloads');
  final opts = options.parse(args);
  if (opts.rest.isNotEmpty) throw ArgumentError(options.usage);
  final native = cliTarget;
  if (!targets.contains(native))
    throw UnsupportedError('Unsupported Dart host for CLI packaging.');
  final output = Directory(opts.option('output')!).absolute;
  final selected = opts.option('target');
  final signMacos = opts.flag('sign-macos');
  if (signMacos && (!Platform.isMacOS || selected != native)) {
    throw ArgumentError('--sign-macos requires the native macOS --target.');
  }
  await output.create(recursive: true);
  final prebuilt = Directory(opts.option('prebuilt')!).absolute;
  final root = File.fromUri(Platform.script).parent.parent;
  final revision = await _revision(root);
  if (!(await File(
    '${root.path}/pubspec.yaml',
  ).readAsLines()).contains('version: $cliVersion')) {
    throw StateError(
      'Match cliVersion in lib/src/version.dart to the package version.',
    );
  }
  final trust = Platform.environment['DEVOLVE_UPDATE_TRUST_DIR'];
  if (trust == null &&
      (Platform.environment['DEVOLVE_UPDATE_PUBLIC_KEY'] ?? '').isNotEmpty) {
    throw StateError('Set DEVOLVE_UPDATE_TRUST_DIR for signed release builds.');
  }
  final policy = trust == null
      ? null
      : await ReleaseKeys.load(Directory(trust));
  final key = policy?.root ?? '';
  if (policy != null) {
    final signer = Platform.environment['DEVOLVE_UPDATE_PUBLIC_KEY'];
    if (signer != null && !policy.keys.contains(signer)) {
      throw StateError('The configured release key is not authorized.');
    }
    for (final file in ['release-keys.json', 'release-keys.json.sig']) {
      await File.fromUri(
        Directory(trust!).uri.resolve(file),
      ).copy(output.uri.resolve(file).toFilePath());
    }
  }
  final gateway = _origin('GAME_ORIGIN', defaultGameOrigin);
  final publisher = _origin('PUBLISHER_ORIGIN', defaultPublisherOrigin);
  final appview = _origin(
    'APPVIEW_ORIGIN',
    publisher == defaultPublisherOrigin ? defaultApiOrigin : publisher,
  );
  final staging = await Directory.systemTemp.createTemp('devolve-cli-');
  try {
    final manifest = <String, Map<String, dynamic>>{};
    for (final target in selected == null ? targets : [selected]) {
      final name = 'devolve-$target.zip';
      final input = File('${prebuilt.path}/$name');
      final includes = File('${output.path}/$name');
      if (selected == null && await input.exists()) {
        await input.copy(includes.path);
      } else {
        final compileHere = target == native || target.startsWith('linux-');
        if (!compileHere && selected == null) continue;
        if (!compileHere) {
          throw ArgumentError('Build $target on a matching Dart host.');
        }
        final executable = target.startsWith('windows-')
            ? 'devolve.exe'
            : 'devolve';
        final binary = File('${staging.path}/$executable');
        await dartCommand(root, [
          'compile',
          'exe',
          if (target != native) ...[
            '--target-os=linux',
            '--target-arch=${target.endsWith('arm64') ? 'arm64' : 'x64'}',
          ],
          '-DDEVOLVE_REVISION=$revision',
          '-DDEVOLVE_UPDATE_ROOT_KEY=$key',
          if (policy != null) ...[
            '-DDEVOLVE_MIN_KEY_VERSION=${policy.version}',
            '-DDEVOLVE_MIN_KEY_DIGEST=${policy.digest}',
          ],
          '-DDEVOLVE_AGENT_PUBLISHER=$publisher',
          '-DDEVOLVE_AGENT_GATEWAY=$gateway',
          '-DPUBLISHER_ORIGIN=$publisher',
          '-DGAME_ORIGIN=$gateway',
          '-DAPPVIEW_ORIGIN=$appview',
          '-o',
          binary.path,
          'bin/devolve.dart',
        ]);
        if (signMacos) {
          final signer = await Process.start(
            '/bin/bash',
            ['tool/sign_macos.sh', binary.path],
            workingDirectory: root.path,
            mode: ProcessStartMode.inheritStdio,
          );
          if (await signer.exitCode != 0) {
            throw StateError('macOS publisher CLI signing failed.');
          }
        }
        final file = ArchiveFile(
          executable,
          await binary.length(),
          await binary.readAsBytes(),
        )..mode = 0x81ed;
        final license = await File(
          '${root.parent.parent.path}/LICENSE',
        ).readAsBytes();
        final metadata = utf8.encode(
          jsonEncode({
            'format': 1,
            'target': target,
            'version': cliVersion,
            'revision': revision,
            if (key.isNotEmpty) 'updateKey': key,
          }),
        );
        final zip = ZipEncoder().encodeBytes(
          Archive()
            ..addFile(file)
            ..addFile(ArchiveFile('LICENSE', license.length, license))
            ..addFile(ArchiveFile('release.json', metadata.length, metadata)),
          modified: DateTime.utc(2020),
        );
        // The archive encoder writes the DOS host marker even for POSIX files.
        // Mark the executable (the first entry) as Unix so unzip honors its mode.
        if (!target.startsWith('windows-')) {
          final bytes = ByteData.sublistView(zip);
          final footer = zip.length - 22;
          final directory = bytes.getUint32(footer + 16, Endian.little);
          if (bytes.getUint32(footer, Endian.little) != 0x06054b50 ||
              bytes.getUint32(directory, Endian.little) != 0x02014b50) {
            throw StateError('Unexpected CLI ZIP directory.');
          }
          bytes.setUint8(directory + 5, 3);
        }
        await includes.writeAsBytes(zip);
      }
      final bytes = await includes.readAsBytes();
      manifest[target] = {
        ...archiveMetadata(bytes, target),
        'file': name,
        'sha256': sha256.convert(bytes).toString(),
      };
    }
    await File('${output.path}/downloads.json').writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
    );
  } finally {
    await staging.delete(recursive: true);
  }
}
