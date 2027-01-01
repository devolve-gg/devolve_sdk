import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Deterministic SHA-256 hex fingerprint for a `(scope, worldKey)` pair.
String checkpointKey(String scope, String worldKey) =>
    sha256.convert(utf8.encode(jsonEncode([scope, worldKey]))).toString();

/// Platform namespaces cannot be claimed as custom game or player collections.
bool isReservedCollection(String name) => const [
  'com.atproto.',
  'app.bsky.',
  'gg.devolve.',
].any(name.startsWith);

bool approvedCollection(Object? value) =>
    value is String &&
    value.length <= 240 &&
    RegExp(
      r'^(?:[a-z][a-z0-9-]{0,61}\.){2,}[A-Za-z][A-Za-z0-9]{0,62}$',
    ).hasMatch(value) &&
    !isReservedCollection(value);
