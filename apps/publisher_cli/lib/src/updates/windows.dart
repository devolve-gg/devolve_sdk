import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as path;

/// Windows locks running images. A short-lived helper waits for this process
/// and uses ReplaceFile on the same volume. No paths are interpolated as code.
Future<void> scheduleWindowsUpdate(File installed, File next) {
  // Windows PowerShell fails before it runs any script in a detached process.
  // Keep the normal child process ports in a short-lived isolate so that the
  // CLI can exit after the handshake while the helper waits on its handle.
  return Isolate.run(() => _startHelper(installed.path, next.path));
}

Future<void> _startHelper(String current, String staged) async {
  final shell = path.join(
    Platform.environment['SystemRoot']!,
    'System32',
    'WindowsPowerShell',
    'v1.0',
    'powershell.exe',
  );
  final command = base64Encode([
    for (final unit in _replace.codeUnits) ...[unit & 255, unit >> 8],
  ]);
  Future<String> digest(String file) async =>
      (await sha256.bind(File(file).openRead()).first).toString();
  final helper = await Process.start(
    shell,
    ['-NoProfile', '-NonInteractive', '-EncodedCommand', command],
    environment: {
      'DEVOLVE_PARENT': '$pid',
      'DEVOLVE_OLD': current,
      'DEVOLVE_NEW': staged,
      'DEVOLVE_BEFORE': await digest(current),
      'DEVOLVE_AFTER': await digest(staged),
    },
  );
  // Windows PowerShell needs valid standard handles at startup. Wait until
  // the helper has opened the parent handle before reporting a pending update.
  final errors = helper.stderr.listen((_) {});
  try {
    await helper.stdin.close();
    final ready = await helper.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .firstWhere((_) => true, orElse: () => '')
        .timeout(const Duration(seconds: 15));
    if (ready != 'ready') {
      throw StateError('Windows update helper failed to start.');
    }
  } catch (_) {
    helper.kill();
    rethrow;
  } finally {
    await errors.cancel();
  }
}

const _replace = r'''
$ErrorActionPreference = 'Stop'
$old = $env:DEVOLVE_OLD
$new = $env:DEVOLVE_NEW
$stage = [IO.Path]::GetDirectoryName($new)
$backup = [IO.Path]::Combine($stage, 'previous.exe')
$lock = $null
function Digest([string]$file) {
  $hash = [Security.Cryptography.SHA256]::Create()
  $stream = [IO.File]::OpenRead($file)
  try { [BitConverter]::ToString($hash.ComputeHash($stream)).Replace('-', '') }
  finally { $stream.Dispose(); $hash.Dispose() }
}
try {
  $parent = [Diagnostics.Process]::GetProcessById([int]$env:DEVOLVE_PARENT)
  [void]$parent.Handle
  [Console]::WriteLine('ready')
  [Console]::Out.Flush()
  if (!$parent.WaitForExit(30000)) { throw 'CLI still running' }
  $lock = [IO.File]::Open("$old.update.lock", 'OpenOrCreate', 'Write', 'None')
  if ((Digest $old) -ne $env:DEVOLVE_BEFORE -or (Digest $new) -ne $env:DEVOLVE_AFTER) {
    throw 'Executable changed'
  }
  [IO.File]::Replace($new, $old, $backup)
  try {
    if ((Digest $old) -ne $env:DEVOLVE_AFTER) { throw 'Checksum mismatch' }
    $info = [Diagnostics.ProcessStartInfo]::new($old, 'version --json')
    $info.UseShellExecute = $false
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.CreateNoWindow = $true
    $check = [Diagnostics.Process]::Start($info)
    if (!$check.WaitForExit(15000)) { $check.Kill(); $check.WaitForExit(); throw 'Timeout' }
    if ($check.ExitCode -ne 0) { throw 'Version check failed' }
  } catch {
    [IO.File]::Replace($backup, $old, $new)
    throw
  }
  [IO.File]::Delete($backup)
} finally {
  if ($lock) { $lock.Dispose() }
  if (![IO.File]::Exists($backup)) {
    [IO.File]::Delete($new)
    [IO.Directory]::Delete($stage)
  }
}
''';
