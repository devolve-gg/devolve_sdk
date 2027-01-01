import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import '../records/public_records.dart';
import 'browser_oauth_bridge.dart';
import 'browser_public_oauth.dart';

export 'browser_public_oauth.dart' show completePlayerOAuthCallback;

String? _hostSetting(String key) {
  final host = globalContext['devolve'];
  if (!host.isA<JSObject>()) return null;
  final raw = (host as JSObject)[key];
  return raw.isA<JSString>() ? (raw as JSString).toDart : null;
}

Uri? hostedRealtimeOrigin() {
  final value = _hostSetting('realtimeOrigin');
  return value == null ? null : Uri.tryParse(value);
}

Uri? hostedPageUrl() {
  final url = Uri.tryParse(_hostSetting('url') ?? '');
  return url != null &&
          {'http', 'https'}.contains(url.scheme) &&
          url.hasAuthority
      ? url
      : null;
}

Future<PlayerSession>? signInBrowserPlayer(
  String handle, {
  required Uri appView,
  Uri? clientId,
  Uri? plcDirectory,
}) {
  final hostedClient = _hostSetting('oauthClientId');
  if (hostedClient != null) {
    final configuredAppView = Uri.tryParse(_hostSetting('appView') ?? '');
    final page = Uri.tryParse(_hostSetting('url') ?? '');
    if (configuredAppView == null ||
        !configuredAppView.hasAuthority ||
        configuredAppView.origin != appView.origin ||
        page == null ||
        !page.hasAuthority ||
        (clientId != null && clientId.toString() != hostedClient)) {
      throw StateError(
        'Use the OAuth client and AppView configured by this Game CDN.',
      );
    }
    return browserPlayerFromHost(page, handle);
  }
  if (clientId == null) {
    throw StateError(
      'Provide oauthClientId for browser sign-in, or opt into serverSideOAuth.',
    );
  }
  return openPublicPlayerOAuth(
    clientId: clientId,
    appView: appView,
    handle: handle,
    plcDirectory: plcDirectory,
  ).then((grant) => grant.player(handle));
}

void closeBrowserPlayer(PlayerSession? player) {
  if (player == null) return;
  final client = authorizedSessionDetails(player)?.client;
  if (client is BrowserPlayerGrant || client is BrowserPlayerBridgeClient) {
    client?.close();
  }
}
