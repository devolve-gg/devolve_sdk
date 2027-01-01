import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' show Ed25519;

import '../lib/src/updates/trust.dart';
import '../lib/src/version.dart';
import 'bundle_agent.dart' show archiveMetadata;

/// Run separately from compilation. Never pass the seed to a build or subprocess.
Future<void> main(List<String> args) async {
  if (args.length != 1 || stdin.hasTerminal) {
    throw ArgumentError(
      'Usage: dart run tool/sign_release.dart --public-key|DIRECTORY < seed.base64',
    );
  }
  final List<int> seed;
  try {
    seed = base64Decode((await stdin.transform(utf8.decoder).join()).trim());
  } on FormatException {
    // The decoder's diagnostic can include the private input.
    throw ArgumentError('Invalid base64 Ed25519 seed.');
  }
  if (seed.length != 32)
    throw ArgumentError('Expected a 32-byte Ed25519 seed.');
  final algorithm = Ed25519();
  final pair = await algorithm.newKeyPairFromSeed(seed);
  final key = base64Encode((await pair.extractPublicKey()).bytes);
  if (args.single == '--public-key') {
    stdout.writeln(key);
    return;
  }
  final dir = Directory(args.single);
  final trust = Platform.environment['DEVOLVE_UPDATE_TRUST_DIR'];
  if (trust == null)
    throw StateError(
      'Set DEVOLVE_UPDATE_TRUST_DIR to the trusted public directory.',
    );
  final trusted = await ReleaseKeys.load(Directory(trust));
  final root = trusted.root;
  final policy = await ReleaseKeys.verify(
    root,
    await File.fromUri(dir.uri.resolve('release-keys.json')).readAsBytes(),
    await File.fromUri(dir.uri.resolve('release-keys.json.sig')).readAsBytes(),
  );
  if (policy.digest != trusted.digest || !policy.keys.contains(key)) {
    throw StateError(
      'Stale authorization or unauthorized release signing key.',
    );
  }
  final manifest = File.fromUri(dir.uri.resolve('downloads.json'));
  final bytes = await manifest.readAsBytes();
  final entries = jsonDecode(utf8.decode(bytes));
  if (entries is! Map || entries.isEmpty || bytes.length > 65536) {
    throw const FormatException('Invalid CLI manifest.');
  }
  for (final target in entries.keys) {
    final entry = entries[target];
    final file = 'devolve-$target.zip';
    if (!targets.contains(target) || entry is! Map || entry['file'] != file) {
      throw const FormatException('Invalid CLI target.');
    }
    final zip = await File.fromUri(dir.uri.resolve(file)).readAsBytes();
    final metadata = archiveMetadata(zip, target);
    if (metadata['updateKey'] != root ||
        metadata['version'] != cliVersion ||
        metadata.entries.any((e) => entry[e.key] != e.value) ||
        entry['sha256'] != sha256.convert(zip).toString()) {
      throw StateError('Check the key, version and checksum for $file.');
    }
  }
  final signature = await algorithm.sign(bytes, keyPair: pair);
  await policy.verifyDownload(bytes, signature.bytes);
  await File('${manifest.path}.sig').writeAsBytes(signature.bytes, flush: true);
  stdout.writeln('Signed ${entries.length} downloads with public key $key');
}
