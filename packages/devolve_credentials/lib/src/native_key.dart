import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:win32/win32.dart' as win;

import 'macos_key.dart';

Future<void> storeNativeKey(String app, String id, List<int> key) async {
  if (Platform.isMacOS) {
    macKeychain(app, id, key);
  } else if (Platform.isWindows) {
    using((arena) {
      final data = arena<Uint8>(key.length);
      data.asTypedList(key.length).setAll(0, key);
      final item = arena<win.CREDENTIAL>();
      item.ref
        ..Type = win.CRED_TYPE_GENERIC
        ..TargetName = '$app/$id'.toNativeUtf16(allocator: arena)
        ..UserName = app.toNativeUtf16(allocator: arena)
        ..Persist = win.CRED_PERSIST_LOCAL_MACHINE
        ..CredentialBlobSize = key.length
        ..CredentialBlob = data;
      if (win.CredWrite(item, 0) == 0) throw StateError('CredWrite failed.');
    });
  } else if (Platform.isLinux) {
    await _secretTool([
      'store',
      '--label=$app',
      'application',
      app,
      'id',
      id,
    ], key);
  } else {
    throw UnsupportedError('No native credential backend.');
  }
}

Future<List<int>> readNativeKey(String app, String id) async {
  if (Platform.isMacOS) return macKeychain(app, id, null)!;
  if (Platform.isWindows) {
    return using((arena) {
      final result = arena<Pointer<win.CREDENTIAL>>();
      final target = '$app/$id'.toNativeUtf16(allocator: arena);
      if (win.CredRead(target, win.CRED_TYPE_GENERIC, 0, result) == 0) {
        throw StateError('CredRead failed.');
      }
      try {
        final item = result.value.ref;
        if (item.CredentialBlobSize != 32) throw const FormatException();
        return Uint8List.fromList(item.CredentialBlob.asTypedList(32));
      } finally {
        win.CredFree(result.value);
      }
    });
  }
  if (Platform.isLinux) {
    return base64Decode(
      await _secretTool(['lookup', 'application', app, 'id', id], null),
    );
  }
  throw UnsupportedError('No native credential backend.');
}

// Use a fixed executable and pipe key material through stdin, never argv.
Future<String> _secretTool(List<String> args, List<int>? key) async {
  final process = await Process.start('/usr/bin/secret-tool', args);
  final output = process.stdout.transform(utf8.decoder).join();
  final errors = process.stderr.drain<void>();
  if (key != null) process.stdin.write(base64Encode(key));
  await process.stdin.close();
  final status = await process.exitCode;
  await errors;
  final value = await output;
  if (status != 0) throw StateError('Secret Service request failed.');
  return value.trim();
}
