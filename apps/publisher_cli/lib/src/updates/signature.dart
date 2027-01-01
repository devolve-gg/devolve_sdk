import 'dart:convert';

import 'package:cryptography/cryptography.dart';

import '../failure.dart';

SimplePublicKey releasePublicKey(String encoded) {
  final bytes = base64Decode(encoded);
  if (bytes.length != 32 || base64Encode(bytes) != encoded) {
    throw const FormatException('Expected a base64 Ed25519 public key.');
  }
  return SimplePublicKey(bytes, type: KeyPairType.ed25519);
}

Future<void> verifyManifest(
  List<int> bytes,
  List<int> signature,
  String key,
) async {
  if (!await validSignature(bytes, signature, key)) {
    throw const CliFailure(
      'update_signature',
      'Invalid CLI release signature.',
    );
  }
}

Future<bool> validSignature(
  List<int> bytes,
  List<int> signature,
  String key,
) async =>
    signature.length == 64 &&
    await Ed25519().verify(
      bytes,
      signature: Signature(signature, publicKey: releasePublicKey(key)),
    );
