import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import '../../player_oauth_return.dart';

void receivePlayerOAuthReturn() {
  if (Uri.base.hasAuthority) publishPlayerOAuthReturn();
}

Uri? hostedAppView() {
  final host = globalContext['devolve'];
  if (!host.isA<JSObject>()) return null;
  final appView = (host as JSObject)['appView'];
  if (!appView.isA<JSString>()) return null;
  final raw = (appView as JSString).toDart;
  return raw.isEmpty ? null : Uri.tryParse(raw);
}

final class OAuthBrowser {
  OAuthBrowser._(this.returnTo, this._popup, this._hosted, this._id) {
    _listener = (web.Event event) {
      final data = (event as web.MessageEvent).data;
      if (data.isA<JSString>()) _accept((data as JSString).toDart);
    }.toJS;
    if (!_hosted) {
      _channel = web.BroadcastChannel(playerOAuthChannel);
      _channel!.addEventListener('message', _listener);
    } else {
      _listener = (web.Event event) {
        final detail = (event as web.CustomEvent).detail;
        if (detail.isA<JSString>()) _accept((detail as JSString).toDart);
      }.toJS;
      web.window.addEventListener(playerOAuthChannel, _listener);
    }
  }

  final Uri returnTo;
  final web.Window? _popup;
  final bool _hosted;
  final String _id;
  web.BroadcastChannel? _channel;
  late JSFunction _listener;
  final _result = Completer<String>();
  String? _flow;

  static Future<OAuthBrowser> open(
    String id,
    Uri appView,
    String handle,
    String challenge,
  ) {
    // Open synchronously while the initiating click is still active.
    final host = globalContext['devolve'];
    if (host.isA<JSObject>()) {
      final api = host as JSObject;
      final url = api['url'];
      if (hostedAppView() != null && url.isA<JSString>()) {
        if (hostedAppView()?.origin != appView.origin) {
          throw StateError('Use the Game CDN’s AppView for hosted sign-in.');
        }
        final browser = OAuthBrowser._(
          Uri.parse((url as JSString).toDart).removeFragment(),
          null,
          true,
          id,
        );
        browser._tellHost('open', handle: handle, challenge: challenge);
        return Future.value(browser);
      }
    }
    final popup = web.window.open('about:blank', '_blank');
    if (popup == null) {
      throw StateError(
        'The sign-in window was blocked. Start sign-in from a button.',
      );
    }
    popup.opener = null;
    return Future.value(
      OAuthBrowser._(Uri.base.removeFragment(), popup, false, id),
    );
  }

  void _tellHost(String action, {String? handle, String? challenge}) {
    if (!_hosted) return;
    web.window.parent?.postMessage(
      {
        'type': 'game-oauth',
        'action': action,
        'id': _id,
        'handle': ?handle,
        'challenge': ?challenge,
      }.jsify(),
      returnTo.origin.toJS,
    );
  }

  void _accept(String value) {
    if (value == 'blocked:$_id' && !_result.isCompleted) {
      _result.complete('blocked');
    } else if (value == 'error:$_id' && !_result.isCompleted) {
      _result.complete('error');
    } else if (_hosted && value.startsWith('$_id:') && !_result.isCompleted) {
      final handoff = value.substring(_id.length + 1);
      if (playerOAuthCode.hasMatch(handoff)) _result.complete(handoff);
    } else if (!_hosted &&
        playerOAuthCode.hasMatch(value) &&
        value.startsWith('$_flow.') &&
        !_result.isCompleted) {
      _result.complete(value.split('.').last);
    }
  }

  Future<String>? get hostedResult => _hosted
      ? _result.future.timeout(const Duration(minutes: 6)).then((result) {
          if (result == 'blocked')
            throw StateError(
              'The sign-in window was blocked. Start sign-in from a button.',
            );
          if (result == 'error')
            throw StateError('AppView sign-in could not start.');
          return result;
        })
      : null;

  Future<String> authorize(Uri url, String flow, Duration timeout) async {
    _flow = flow;
    _popup?.location.replace(url.toString());
    final result = await _result.future.timeout(timeout);
    if (result == 'blocked') {
      throw StateError(
        'The sign-in window was blocked. Start sign-in from a button.',
      );
    }
    return result;
  }

  Future<void> close() async {
    _channel?.close();
    web.window.removeEventListener(playerOAuthChannel, _listener);
    _tellHost('close');
    _popup?.close();
  }
}
