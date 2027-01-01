import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import '../lib/player_browser.dart';

@JS('Object.defineProperty')
external void _define(JSObject object, String name, JSObject descriptor);

@JS('Object.freeze')
external JSObject _freeze(JSObject object);

@JS('String')
external String _string(JSAny? value);

@JS('parent')
external web.Window get _parent;

@JSExport()
class _GameStorage {
  _GameStorage(this._entries, this._notify);
  final Map<String, String> _entries;
  final void Function(String, [String?, String?]) _notify;

  int get length => _entries.length;
  String? key(int index) =>
      index >= 0 && index < length ? _entries.keys.elementAt(index) : null;
  String? getItem(JSAny? key) => _entries[_string(key)];

  void setItem(JSAny? key, JSAny? value) {
    final name = _string(key), content = _string(value);
    final previous = _entries[name];
    final used =
        storageSize(_entries) -
        (previous == null ? 0 : name.length + previous.length);
    if (name.length > 512 ||
        content.length > 32768 ||
        (previous == null && _entries.length >= 128) ||
        used + name.length + content.length > 65536) {
      throw web.DOMException('Game storage is full.', 'QuotaExceededError');
    }
    _entries[name] = content;
    _notify('set', name, content);
  }

  void removeItem(JSAny? key) {
    final name = _string(key);
    _entries.remove(name);
    _notify('remove', name);
  }

  void clear() {
    _entries.clear();
    _notify('clear');
  }
}

class _Frame {
  _Frame(this.options);
  final Message options;
  String get origin => options['origin'] as String;

  void _post(Message message) {
    _parent.postMessage(message.jsify(), origin.toJS);
  }

  // Use a stable CID-qualified URL across game updates. If the active
  // catalog has moved on, retrieve the same path from this frame's build.
  Future<web.Response> _fetchAsset(String path) async {
    final cid = (options['deferred'] as Map?)?[path];
    if (cid is! String)
      throw const FormatException('Expected a declared deferred asset.');
    Future<web.Response> get(Uri url) => web.window
        .fetch(url.toString().toJS, web.RequestInit(credentials: 'omit'))
        .toDart;
    if (options['catalogAssets'] case final String base) {
      final response = await get(
        Uri.parse(
          base,
        ).resolve(path).replace(queryParameters: {'devolve-cid': cid}),
      );
      if (response.status != 404) return response;
    }
    return get(Uri.parse(options['assets'] as String).resolve(path));
  }

  void mount() {
    var pageUrl = options['url'] as String;
    for (final area in storageAreas) {
      final store = _GameStorage(readEntries(options[area]), (
        op, [
        key,
        value,
      ]) {
        _post({
          'type': 'game-storage',
          'area': area,
          'op': op,
          'key': ?key,
          'value': ?value,
        });
      });
      final descriptor = JSObject();
      descriptor['value'] = createJSInteropWrapper(store);
      _define(web.window, area, descriptor);
    }
    listen(web.document, 'click', (raw) {
      final event = raw as web.MouseEvent;
      final target = event.target;
      if (!target.isA<web.Element>()) return;
      final link =
          (target as web.Element).closest('a[href]') as web.HTMLAnchorElement?;
      if (link == null ||
          event.defaultPrevented ||
          event.button != 0 ||
          link.hasAttribute('download') ||
          link.getAttribute('href')!.startsWith('#') ||
          (link.target.isNotEmpty && link.target != '_self'))
        return;
      final dest = Uri.parse(link.href);
      if (link.href.startsWith(options['assets'] as String) &&
          RegExp(r'\.html?$', caseSensitive: false).hasMatch(dest.path)) {
        event.preventDefault();
        _post({'type': 'game-navigate', 'url': link.href});
      }
    });
    listen(web.window, 'message', (raw) {
      final event = raw as web.MessageEvent;
      if (!sameWindow(event.source, _parent) || event.origin != origin) return;
      final data = messageData(event.data);
      if (data?['type'] == 'game-hash' &&
          data?['hash'] is String &&
          data?['url'] is String) {
        pageUrl = data!['url'] as String;
        web.window.dispatchEvent(
          web.CustomEvent(
            'devolve-hash',
            web.CustomEventInit(detail: data['hash'].jsify()),
          ),
        );
      }
      if (data?['type'] == 'devolve:player-oauth' && data?['code'] is String) {
        web.window.dispatchEvent(
          web.CustomEvent(
            'devolve:player-oauth',
            web.CustomEventInit(detail: (data!['code'] as String).toJS),
          ),
        );
      }
    });

    final api = JSObject();
    api['fetchAsset'] = ((String path) => _fetchAsset(path).toJS).toJS;
    var ready = false;
    api['reportReady'] = (() {
      if (ready) return;
      ready = true;
      web.window.performance.mark('devolve.ready');
      _post({'type': 'game-ready'});
    }).toJS;
    api['scope'] = (options['scope'] as String).toJS;
    final pageUrlDescriptor = JSObject()..['get'] = (() => pageUrl.toJS).toJS;
    _define(api, 'url', pageUrlDescriptor);
    api['matchUrl'] = ((options['matchUrl'] ?? options['url']) as String).toJS;
    api['release'] = (options['worker'] as String?)?.toJS;
    if (options['appView'] case final String appView)
      api['appView'] = appView.toJS;
    for (final key in ['oauthClientId', 'realtimeOrigin']) {
      if (options[key] case final String value when value.isNotEmpty) {
        api[key] = value.toJS;
      }
    }
    if (options['agent'] case final String instructions)
      api['agentInstructions'] = instructions.toJS;
    api['guestVault'] = ((JSObject request, web.MessagePort port) {
      _parent.postMessage(
        {'type': 'game-guest-vault', 'request': request}.jsify(),
        origin.toJS,
        [port].toJS,
      );
    }).toJS;
    api['connectDesignMode'] = ((web.MessagePort port) {
      _parent.postMessage(
        {'type': 'game-design-mode'}.jsify(),
        origin.toJS,
        [port].toJS,
      );
    }).toJS;
    api['openDesignSocket'] =
        ((String id, String tabKey, String start, web.MessagePort port) {
          _parent.postMessage(
            {
              'type': 'game-design-socket',
              'id': id,
              'tabKey': tabKey,
              'start': start,
            }.jsify(),
            origin.toJS,
            [port].toJS,
          );
        }).toJS;
    api['setHash'] = ((JSAny? value) {
      if (!value.isA<JSString>()) return;
      final hash = (value as JSString).toDart;
      if (hash.length <= 4096) _post({'type': 'game-hash', 'hash': hash});
    }).toJS;
    globalContext['devolve'] = _freeze(api);
  }
}

void main() {
  final source = web.document.getElementById('devolve-frame-options')!;
  final options = Map<String, Object?>.from(
    jsonDecode(source.textContent!) as Map,
  );
  source.remove();
  _Frame(options).mount();
}
