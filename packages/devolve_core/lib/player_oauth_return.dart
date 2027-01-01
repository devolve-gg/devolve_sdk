/// Browser callback shared by the SDK and the hosted game shell.
library;

import 'dart:js_interop';

import 'package:web/web.dart' as web;

const playerOAuthChannel = 'devolve:player-oauth';
final playerOAuthCode = RegExp(r'^[A-Za-z0-9_-]{24}\.[A-Za-z0-9_-]{43}$');

/// Relays a one-time callback code to the window that started sign-in.
bool publishPlayerOAuthReturn() {
  final page = Uri.base;
  final fragment = page.fragment;
  if (!fragment.startsWith('devolveOAuth=')) return false;
  final code = fragment.substring('devolveOAuth='.length);
  if (!playerOAuthCode.hasMatch(code)) return false;
  web.window.history.replaceState(null, '', page.removeFragment().toString());
  final channel = web.BroadcastChannel(playerOAuthChannel);
  channel.postMessage(code.toJS);
  channel.close();
  web.window.close();
  return true;
}
