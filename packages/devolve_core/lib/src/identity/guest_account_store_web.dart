import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'browser_guest_vault.dart';
import 'guest_account_store.dart';

/// Browser storage for guest recovery keys. Older plaintext entries migrate
/// on first use, after the encrypted copy has been written successfully.
final class WebGuestAccountStore implements GuestAccountStore {
  WebGuestAccountStore({this.key = 'devolve.guest-account', this.passphrase});

  factory WebGuestAccountStore.forNode(Uri nodeUrl, {String? passphrase}) =>
      WebGuestAccountStore(
        key: 'devolve.guest-account:${nodeUrl.origin}',
        passphrase: passphrase,
      );

  final String key;
  final String? passphrase;
  late final _vault = BrowserGuestVault(key, passphrase: passphrase);

  @override
  Future<GuestDeviceAccount?> load() async {
    final encrypted = await _access('load');
    if (encrypted != null) {
      _removeLegacy();
      return GuestDeviceAccount.decode(encrypted);
    }
    String? legacy;
    try {
      legacy = web.window.localStorage.getItem(key);
    } catch (_) {
      return null;
    }
    if (legacy == null || legacy.isEmpty) return null;
    final GuestDeviceAccount account;
    try {
      account = GuestDeviceAccount.decode(legacy);
    } on FormatException {
      return null;
    }
    await save(account);
    return account;
  }

  @override
  Future<void> save(GuestDeviceAccount account) async {
    await _access('save', jsonEncode(account.toJson()));
    _removeLegacy();
  }

  @override
  Future<void> clear() async {
    await _access('clear');
    _removeLegacy();
  }

  void _removeLegacy() {
    try {
      web.window.localStorage.removeItem(key);
    } catch (_) {
      // Local storage is only used when upgrading an existing browser.
    }
  }

  Future<String?> _access(String action, [String? value]) async {
    final host = globalContext['devolve'];
    if (Uri.base.scheme == 'about' &&
        host.isA<JSObject>() &&
        (host as JSObject)['guestVault'].isA<JSFunction>()) {
      final channel = web.MessageChannel();
      final port = channel.port1;
      final result = Completer<String?>();
      port.onmessage = ((web.MessageEvent event) {
        final data = event.data as JSObject;
        if (data['ok'] == true.toJS) {
          result.complete((data['value'] as JSString?)?.toDart);
        } else {
          result.completeError(
            StateError('Could not access the hosted guest vault.'),
          );
        }
      }).toJS;
      try {
        host.callMethod(
          'guestVault'.toJS,
          {
            'action': action,
            'key': key,
            'value': ?value,
            'passphrase': ?passphrase,
          }.jsify(),
          channel.port2,
        );
        return await result.future.timeout(const Duration(seconds: 10));
      } finally {
        port.close();
      }
    }
    switch (action) {
      case 'load':
        return _vault.load();
      case 'save':
        await _vault.save(value!);
      case 'clear':
        await _vault.clear();
    }
    return null;
  }
}

GuestAccountStore encryptedBrowserGuestAccountStore({
  Uri? nodeUrl,
  String? passphrase,
}) => nodeUrl == null
    ? WebGuestAccountStore(passphrase: passphrase)
    : WebGuestAccountStore.forNode(nodeUrl, passphrase: passphrase);

GuestAccountStore defaultGuestAccountStore([Uri? nodeUrl]) =>
    encryptedBrowserGuestAccountStore(nodeUrl: nodeUrl);
