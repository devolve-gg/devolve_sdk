/// Protected, purpose-bound credentials for native Devolve tools.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'src/native_key.dart';

/// Keep only authenticated ciphertext alongside the CLI's transactional state.
/// Native stores hold a random wrapping key, avoiding platform item-size limits.
final class CredentialVault {
  CredentialVault(this.directory, this.application, {File? keyFile})
    : _keyFile = keyFile ?? _configuredFile();

  final Directory directory;
  final String application;
  final File? _keyFile;
  static const _prefix = 'devolve:v1:';
  static final _cipher = AesGcm.with256bits();
  Future<SecretKey>? _pending;
  Future<SecretKey> _key({required bool create}) =>
      _pending ??= _loadKey(create: create);

  static File? _configuredFile() {
    final path = Platform.environment['DEVOLVE_CREDENTIAL_KEY_FILE'];
    return path == null ? null : File(path);
  }

  static bool isSealed(String value) => value.startsWith(_prefix);

  /// Check an existing key without generating one or returning key material.
  /// A fresh installation with no configured key file has no key yet.
  Future<bool> checkKey() async {
    if (_keyFile == null &&
        await FileSystemEntity.type(_marker.path, followLinks: false) ==
            FileSystemEntityType.notFound) {
      return false;
    }
    await _key(create: false);
    return true;
  }

  File get _marker => File.fromUri(directory.uri.resolve('credential-key-id'));

  List<int> _aad(String purpose) =>
      utf8.encode(jsonEncode([_prefix, application, purpose]));

  Future<String> seal(String purpose, String plaintext) async {
    final box = await _cipher.encrypt(
      utf8.encode(plaintext),
      secretKey: await _key(create: true),
      aad: _aad(purpose),
    );
    return _prefix + base64Encode(box.concatenation());
  }

  Future<String> open(String purpose, String value) async {
    final key = await _key(create: false);
    try {
      if (!isSealed(value)) throw const FormatException();
      final box = SecretBox.fromConcatenation(
        base64Decode(value.substring(_prefix.length)),
        nonceLength: _cipher.nonceLength,
        macLength: _cipher.macAlgorithm.macLength,
      );
      return utf8.decode(
        await _cipher.decrypt(box, secretKey: key, aad: _aad(purpose)),
      );
    } catch (_) {
      throw StateError(
        'Cannot authenticate this credential. Check the configured key or sign in again.',
      );
    }
  }

  Future<SecretKey> _loadKey({required bool create}) async {
    final keyFile = _keyFile;
    if (keyFile != null) {
      if (!keyFile.isAbsolute ||
          await FileSystemEntity.type(keyFile.path, followLinks: false) !=
              FileSystemEntityType.file ||
          (!Platform.isWindows && (await keyFile.stat()).mode & 0x3f != 0) ||
          await keyFile.length() != 32) {
        throw StateError(
          'DEVOLVE_CREDENTIAL_KEY_FILE must be an absolute path to a private, regular 32-byte key file (chmod 600 on Unix).',
        );
      }
      final bytes = await keyFile.readAsBytes();
      if (bytes.length != 32) throw StateError('Invalid credential key file.');
      return SecretKey(bytes);
    }
    // This file contains only the random name of the OS credential. Never
    // replace a missing/locked key with a new key for an existing identifier.
    final marker = _marker;
    try {
      final type = await FileSystemEntity.type(marker.path, followLinks: false);
      if (type != FileSystemEntityType.file &&
          !(create && type == FileSystemEntityType.notFound)) {
        throw const FormatException();
      }
      final handle = await marker.open(mode: FileMode.append);
      try {
        await handle.lock(FileLock.blockingExclusive);
        final length = await handle.length();
        if (length == 0 && create) {
          final random = Random.secure();
          final id = base64UrlEncode(
            List.generate(24, (_) => random.nextInt(256)),
          );
          final key = await _cipher.newSecretKey();
          final bytes = await key.extractBytes();
          await storeNativeKey(application, id, bytes);
          final saved = await readNativeKey(application, id);
          if (SecretKeyData(saved) != SecretKeyData(bytes)) {
            throw StateError('Credential key verification failed.');
          }
          await handle.writeString(id);
          await handle.flush();
          return key;
        }
        if (length != 32) throw const FormatException();
        await handle.setPosition(0);
        final id = ascii.decode(await handle.read(32));
        if (!RegExp(r'^[a-zA-Z0-9_-]{32}$').hasMatch(id)) {
          throw const FormatException();
        }
        final bytes = await readNativeKey(application, id);
        if (bytes.length != 32) throw const FormatException();
        return SecretKey(bytes);
      } finally {
        await handle.close();
      }
    } catch (_) {
      throw StateError(
        'Cannot access the OS credential store. Unlock it, install libsecret-tools on Linux, or configure DEVOLVE_CREDENTIAL_KEY_FILE for headless use.',
      );
    }
  }
}
