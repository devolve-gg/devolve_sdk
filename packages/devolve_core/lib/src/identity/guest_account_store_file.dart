import 'dart:io';

import 'guest_account_store.dart';

/// File-backed durable guest-account storage for native apps: one JSON
/// file in [directory] (the app's documents/support directory), created
/// on first save. Native counterpart of `WebGuestAccountStore`; reached
/// through `package:devolve_core/devolve_io.dart` (the one `dart:io` import,
/// so the web build never sees it).
final class FileGuestAccountStore implements GuestAccountStore {
  FileGuestAccountStore(this.directory, {this.fileName = 'devolve-guest-account.json'});

  final Directory directory;
  final String fileName;

  File get _file => File('${directory.path}${Platform.pathSeparator}$fileName');

  @override
  Future<GuestDeviceAccount?> load() async {
    final file = _file;
    if (!await file.exists()) return null;
    try {
      return GuestDeviceAccount.decode(await file.readAsString());
    } on FormatException {
      return null; // corrupt record: start over rather than break
    }
  }

  @override
  Future<void> save(GuestDeviceAccount account) async {
    if (!await directory.exists()) await directory.create(recursive: true);
    final tmp = File('${_file.path}.tmp.$pid');
    await tmp.writeAsString(account.encode(), flush: true);
    if (!Platform.isWindows) {
      await Process.run('chmod', ['600', tmp.path]);
    }
    await tmp.rename(_file.path);
  }

  @override
  Future<void> clear() async {
    final file = _file;
    if (await file.exists()) await file.delete();
  }
}
