import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../failure.dart';
import 'signature.dart';

const minimumKeyVersion = int.fromEnvironment('DEVOLVE_MIN_KEY_VERSION');
const minimumKeyDigest = String.fromEnvironment('DEVOLVE_MIN_KEY_DIGEST');

/// A root-signed list is authoritative on its own, even if the publisher
/// withholds the new manifest or presents a signature from a revoked key.
final class ReleaseKeys {
  ReleaseKeys._(this.root, this.version, this.digest, this.keys);
  final String root, digest;
  final int version;
  final List<String> keys;

  static Future<ReleaseKeys> verify(
    String root,
    List<int> bytes,
    List<int> signature,
  ) async {
    await verifyManifest(bytes, signature, root);
    final data = jsonDecode(utf8.decode(bytes));
    if (data is! Map ||
        data['type'] != 'devolve-cli-release-keys' ||
        data['format'] != 1 ||
        data['version'] is! int ||
        data['version'] < 1 ||
        data['expires'] is! int ||
        data['keys'] is! List ||
        data['keys'].length > 8 ||
        !(data['keys'] as List).every((k) => k is String && k != root)) {
      throw const FormatException('Invalid CLI key authorization.');
    }
    if (data['expires'] <= DateTime.now().millisecondsSinceEpoch ~/ 1000) {
      throw const CliFailure(
        'update_expired',
        'The release key authorization has expired.',
      );
    }
    final keys = List<String>.from(data['keys']);
    for (final key in keys) {
      releasePublicKey(key);
    }
    return ReleaseKeys._(
      root,
      data['version'],
      sha256.convert(bytes).toString(),
      keys,
    );
  }

  static Future<ReleaseKeys> load(Directory dir) async {
    File file(String name) => File.fromUri(dir.uri.resolve(name));
    return verify(
      (await file('root.pub').readAsString()).trim(),
      await file('release-keys.json').readAsBytes(),
      await file('release-keys.json.sig').readAsBytes(),
    );
  }

  Future<void> verifyDownload(List<int> manifest, List<int> signature) async {
    for (final key in keys) {
      if (await validSignature(manifest, signature, key)) return;
    }
    throw const CliFailure(
      'update_signature',
      'No authorized release key signed this manifest.',
    );
  }

  void _require(int minimum, String hash) {
    if (version < minimum || version == minimum && digest != hash) {
      throw const CliFailure(
        'update_rollback',
        'Rejected an older or conflicting release key authorization.',
      );
    }
  }

  /// One floor per root across publishers. The built-in floor also protects
  /// fresh installations where no local update state exists yet.
  Future<void> remember(Directory dir) async {
    _require(minimumKeyVersion, minimumKeyDigest);
    await dir.create(recursive: true);
    final id = sha256.convert(utf8.encode(root));
    final state = File.fromUri(dir.uri.resolve('$id.json'));
    final lock = await File('${state.path}.lock').open(mode: FileMode.append);
    try {
      await lock.lock();
      if (await state.exists()) {
        final previous = jsonDecode(await state.readAsString());
        if (previous is! Map ||
            previous['version'] is! int ||
            previous['digest'] is! String) {
          throw const FormatException('Invalid saved CLI update state.');
        }
        _require(previous['version'], previous['digest']);
        if (version == previous['version']) return;
      }
      final temp = await dir.createTemp('.key-state-');
      try {
        final file = File.fromUri(temp.uri.resolve('state'));
        await file.writeAsString(
          jsonEncode({'version': version, 'digest': digest}),
          flush: true,
        );
        await file.rename(state.path);
      } finally {
        await temp.delete(recursive: true);
      }
    } finally {
      await lock.close();
    }
  }
}
