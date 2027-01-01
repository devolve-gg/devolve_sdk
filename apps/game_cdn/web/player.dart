import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:devolve_core/player_oauth_return.dart';
import 'package:devolve_core/guest_browser_storage.dart';
import 'package:devolve_core/player_browser_oauth.dart';
import 'package:web/web.dart' as web;

import '../lib/player_browser.dart';
import '../lib/play_telemetry.dart';

bool _saveData() {
  final connection = web.window.navigator['connection'] as JSObject?;
  return connection?['saveData']?.dartify() == true ||
      const ['slow-2g', '2g'].contains(connection?['effectiveType']?.dartify());
}

class _Player {
  final main = web.document.querySelector('main')!;
  final frame = web.document.querySelector('iframe')! as web.HTMLIFrameElement;
  String _info(String name) => main.getAttribute('data-$name') ?? '';
  late final _namespace =
      'devolve.game:${Uri.base.path.replaceFirst(RegExp(r'/at/[a-f0-9]{32}/$'), '/')}';
  static final _html = RegExp(r'\.html?$', caseSensitive: false);
  late final _design = _DesignDock(_info('realtime-origin'));
  web.WebSocket? _designSocket;
  String? _lastPageUrl;
  bool _ready = false;
  web.Window? _oauthPopup;
  String? _oauthRequest;
  String? _oauthFlow;

  Future<void> _oauthMessage(Message data) async {
    final id = data['id'];
    if (id is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) return;
    switch (data['action']) {
      case 'open':
        final handle = data['handle'];
        final challenge = data['challenge'];
        final appView = Uri.tryParse(_info('appview'));
        if (appView == null ||
            appView.host.isEmpty ||
            handle is! String ||
            handle.isEmpty ||
            handle.length > 253 ||
            challenge is! String ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(challenge)) {
          _sendOAuthCode('error:$id');
          return;
        }
        if (_oauthRequest case final previous?)
          _sendOAuthCode('error:$previous');
        _oauthPopup?.close();
        final popup = _oauthPopup = web.window.open('about:blank', '_blank');
        _oauthRequest = id;
        _oauthFlow = null;
        if (popup == null) {
          _sendOAuthCode('blocked:$id');
          return;
        }
        popup.opener = null;
        try {
          final start = appView
              .resolve('/auth/player/start')
              .replace(
                queryParameters: {
                  'handle': handle,
                  'handoff': challenge,
                  'format': 'json',
                  'return': Uri.base.removeFragment().toString(),
                  if (_info('game').isNotEmpty) 'game': _info('game'),
                },
              );
          final response = await web.window
              .fetch(
                start.toString().toJS,
                web.RequestInit(credentials: 'omit', redirect: 'error'),
              )
              .toDart
              .timeout(const Duration(seconds: 60));
          if (_oauthRequest != id) return;
          if (!response.ok) throw const GameFailure('Sign-in could not start.');
          final result =
              jsonDecode((await response.text().toDart).toDart) as Map;
          if (_oauthRequest != id) return;
          final flow = result['flow'];
          if (flow is! String ||
              !RegExp(r'^[A-Za-z0-9_-]{24}$').hasMatch(flow)) {
            throw const GameFailure('Invalid sign-in flow.');
          }
          final url = appView
              .resolve('/auth/continue')
              .replace(queryParameters: {'flow': flow});
          _oauthFlow = flow;
          popup.location.replace(url.toString());
        } catch (_) {
          if (_oauthRequest == id) _sendOAuthCode('error:$id');
        }
      case 'close' when id == _oauthRequest:
        _oauthPopup?.close();
        _oauthPopup = null;
        _oauthRequest = null;
        _oauthFlow = null;
    }
  }

  void _sendOAuthCode(String code) => frame.contentWindow?.postMessage(
    {'type': playerOAuthChannel, 'code': code}.jsify(),
    '*'.toJS,
  );

  /// Play analytics: only when the gateway named a published catalog
  /// game and its build. Null on preview, replay and direct build routes,
  /// which send nothing.
  late final PlayTelemetry? _telemetry = _startTelemetry();

  PlayTelemetry? _startTelemetry() {
    final game = _info('game'), cid = _info('build-cid');
    if (game.isEmpty || cid.isEmpty) return null;
    final telemetry = PlayTelemetry(
      launch: newLaunchId(Random.secure()),
      game: game,
      cid: cid,
      transport: (post: _post, nowMs: _nowMs),
    );
    // Visible time: what counts toward a play. A background tab is not
    // playing.
    listen(web.document, 'visibilitychange', (_) {
      if (web.document.hidden) {
        telemetry.hidden();
      } else {
        telemetry.visible();
      }
    });
    listen(web.window, 'pagehide', (_) => telemetry.pageHide());
    listen(web.window, 'beforeunload', (_) => telemetry.pageHide());
    if (!web.document.hidden) telemetry.visible();
    return telemetry;
  }

  static int _nowMs() => web.window.performance.now().toInt();

  /// Fire-and-forget, no credentials, no referrer (the page already sends
  /// none). `keepalive` lets the pagehide flush outlive the page. The
  /// collector answers 204 whatever happened, so there is nothing to
  /// await and nothing a failure here should do.
  static void _post(String body) {
    try {
      final pending = web.window.fetch(
        '/v1/play-events'.toJS,
        web.RequestInit(
          method: 'POST',
          body: body.toJS,
          credentials: 'omit',
          referrerPolicy: 'no-referrer',
          keepalive: true,
        ),
      );
      pending.toDart.then(
        (_) => null,
        // Analytics never affects play.
        onError: (_) => null,
      );
    } catch (_) {
      // Analytics never affects play.
    }
  }

  web.Storage _storage(String area) => area == 'localStorage'
      ? web.window.localStorage
      : web.window.sessionStorage;

  Map<String, String> _entries(String area) {
    try {
      return readEntries(
        jsonDecode(_storage(area).getItem(_namespace) ?? '[]'),
      );
    } catch (_) {
      return {};
    }
  }

  void _navigate(String url) {
    final assets = _info('assets');
    if (!url.startsWith(assets)) return;
    final target = Uri.parse(url), base = Uri.parse(assets);
    final path = Uri.decodeComponent(target.path.substring(base.path.length));
    if (!_html.hasMatch(path)) return;
    final next = Uri.base.replace(
      queryParameters: {...target.queryParameters, 'page': path},
      fragment: target.fragment,
    );
    web.window.location.assign(next.toString());
  }

  Future<void> _message(web.Event raw) async {
    final event = raw as web.MessageEvent;
    if (!sameWindow(event.source, frame.contentWindow) ||
        event.origin != 'null')
      return;
    final data = messageData(event.data);
    if (data == null) return;
    switch (data['type']) {
      case 'game-ready':
        if (!_ready) {
          _ready = true;
          web.window.performance.mark('devolve.ready');
        }
      case 'game-guest-vault':
        if (event.ports.toDart.singleOrNull case final port?) {
          await _guestVault(port, data['request']);
        }
      case 'game-design-socket':
        if (event.ports.toDart.singleOrNull case final port?) {
          _openDesignSocket(port, data);
        }
      case 'game-design-mode':
        if (event.ports.toDart.singleOrNull case final port?) {
          _design.connect(port);
        }
      case browserOAuthBridgeType:
        final ports = event.ports.toDart;
        final handle = data['handle'];
        final client = Uri.tryParse(_info('oauth-client'));
        final appView = Uri.tryParse(_info('appview'));
        if (ports.length != 1) return;
        if (client == null ||
            !client.hasAuthority ||
            appView == null ||
            !appView.hasAuthority ||
            handle is! String ||
            handle.length > 253) {
          ports.single.postMessage(
            {'error': 'Player OAuth is unavailable for this release.'}.jsify(),
          );
          ports.single.close();
          return;
        }
        await serveBrowserPlayerOAuth(
          ports.single,
          clientId: client,
          appView: appView,
          handle: handle,
        );
      case 'game-oauth':
        await _oauthMessage(data);
      case 'game-hash' when data['hash'] is String:
        final hash = data['hash'] as String;
        if (hash.length <= 4096) {
          final fragment = hash.startsWith('#') ? hash.substring(1) : hash;
          final next = fragment.isEmpty
              ? Uri.base.removeFragment()
              : Uri.base.replace(fragment: fragment);
          if (next != Uri.base) {
            web.window.history.pushState(null, '', next.toString());
            _sendPageUrl();
          }
        }
      case 'game-navigate' when data['url'] is String:
        _navigate(data['url'] as String);
      case 'game-storage':
        final area = data['area'];
        if (area is! String || !storageAreas.contains(area)) return;
        final entries = _entries(area),
            key = data['key'],
            value = data['value'];
        if (data['op'] == 'clear') {
          entries.clear();
        } else if (key is! String || key.length > 512) {
          return;
        } else if (data['op'] == 'remove') {
          entries.remove(key);
        } else if (data['op'] == 'set' &&
            value is String &&
            value.length <= 32768) {
          entries[key] = value;
        } else {
          return;
        }
        if (entries.length > 128 || storageSize(entries) > 65536) return;
        try {
          _storage(area).setItem(
            _namespace,
            jsonEncode([
              for (final entry in entries.entries) [entry.key, entry.value],
            ]),
          );
        } catch (_) {
          // A blocked browser storage area does not prevent play.
        }
    }
  }

  void _agent() {
    final panel = web.document.querySelector('#agent-instructions')!;
    final field = panel.querySelector('textarea')! as web.HTMLTextAreaElement;
    final status = panel.querySelector('output')!;
    field.value =
        'Follow the game developer’s instructions at ${_info('agent')} and ask me to approve publication in my browser.';
    listen(panel.querySelector('button')!, 'click', (_) async {
      try {
        await web.window.navigator.clipboard.writeText(field.value).toDart;
        status.textContent = 'Copied.';
      } catch (_) {
        field.focus();
        field.select();
        status.textContent =
            'Instructions selected. Use your device’s Copy command.';
      }
    });
  }

  Future<void> _guestVault(web.MessagePort port, Object? request) async {
    try {
      if (request is! Map) throw const FormatException();
      final key = request['key'];
      final value = request['value'];
      final passphrase = request['passphrase'];
      if (key is! String ||
          key.isEmpty ||
          key.length > 512 ||
          (value != null && (value is! String || value.length > 32768)) ||
          (passphrase != null && (passphrase is! String || passphrase.length > 1024))) {
        throw const FormatException();
      }
      final vault = BrowserGuestVault(
        jsonEncode([_namespace, key]),
        passphrase: passphrase as String?,
      );
      String? result;
      switch (request['action']) {
        case 'load':
          result = await vault.load();
        case 'save' when value is String:
          await vault.save(value);
        case 'clear':
          await vault.clear();
        default:
          throw const FormatException();
      }
      port.postMessage({'ok': true, 'value': ?result}.jsify());
    } catch (_) {
      port.postMessage({'ok': false}.jsify());
    } finally {
      port.close();
    }
  }

  void _openDesignSocket(web.MessagePort port, Message data) {
    final id = data['id'];
    final tabKey = data['tabKey'];
    final start = data['start'];
    final relay = Uri.tryParse(_info('realtime-origin'));
    final keyPattern = RegExp(r'^[a-f0-9]{64}$');
    void closed() {
      port.postMessage('closed'.toJS);
      port.close();
    }

    if (relay == null ||
        relay.scheme != 'https' ||
        !relay.hasAuthority ||
        id is! String ||
        !keyPattern.hasMatch(id) ||
        tabKey is! String ||
        !keyPattern.hasMatch(tabKey) ||
        !{'0', '1'}.contains(start)) {
      closed();
      return;
    }
    final url = relay.replace(
      scheme: 'wss',
      path: '/agent/backhaul/$id',
      queryParameters: {'start': start as String},
    );
    final web.WebSocket socket;
    try {
      socket = web.WebSocket(
        url.toString(),
        ['devolve-agent-v1'.toJS, tabKey.toJS].toJS,
      )..binaryType = 'arraybuffer';
    } catch (_) {
      closed();
      return;
    }
    _designSocket?.close();
    _designSocket = socket;

    listen(socket, 'open', (_) => port.postMessage('open'.toJS));
    listen(socket, 'message', (raw) {
      final message = (raw as web.MessageEvent).data;
      if (message.isA<JSArrayBuffer>()) port.postMessage(message);
      if (message.isA<JSString>()) {
        final bytes = utf8.encode((message as JSString).toDart);
        port.postMessage(Uint8List.fromList(bytes).buffer.toJS);
      }
    });
    listen(socket, 'close', (_) {
      if (identical(_designSocket, socket)) _designSocket = null;
      closed();
    });
    listen(port, 'message', (raw) {
      final message = (raw as web.MessageEvent).data;
      if (message.isA<JSString>() && (message as JSString).toDart == 'close') {
        socket.close();
      } else if (message.isA<JSUint8Array>() &&
          socket.readyState == web.WebSocket.OPEN) {
        socket.send(message as JSUint8Array);
      }
    });
    port.start();
  }

  void _sendPageUrl() {
    final url = web.window.location.href;
    if (_lastPageUrl == url) return;
    _lastPageUrl = url;
    frame.contentWindow?.postMessage(
      {
        'type': 'game-hash',
        'hash': web.window.location.hash,
        'url': url,
      }.jsify(),
      '*'.toJS,
    );
  }

  Future<void> mount() async {
    if (_info('agent').isNotEmpty) _agent();
    listen(web.window, 'message', _message);
    final oauth = web.BroadcastChannel(playerOAuthChannel);
    listen(oauth, 'message', (event) {
      final value = (event as web.MessageEvent).data;
      if (!value.isA<JSString>()) return;
      final code = (value as JSString).toDart;
      if (code.startsWith('$_oauthFlow.') && playerOAuthCode.hasMatch(code)) {
        _sendOAuthCode('$_oauthRequest:$code');
      }
    });
    listen(web.window, 'popstate', (_) => _sendPageUrl());
    listen(web.window, 'hashchange', (_) => _sendPageUrl());
    // First visible mount of the published shell: the launch attempt.
    _telemetry?.start();
    try {
      final entry = _info('entry');
      final entryStarted = _nowMs();
      final response = await web.window
          .fetch(entry.toJS, web.RequestInit(credentials: 'same-origin'))
          .toDart;
      final entryMs = _nowMs() - entryStarted;
      if (!response.ok) {
        _telemetry?.failed(PlayFailureKind.entryStatus, entryMs: entryMs);
        throw const GameFailure('The entry page could not be loaded.');
      }
      final html = (await response.text().toDart).toDart;
      final template = web.HTMLTemplateElement();
      final base = web.HTMLBaseElement()..href = entry;
      final options = web.HTMLScriptElement()
        ..id = 'devolve-frame-options'
        ..type = 'application/json'
        ..textContent = jsonEncode({
          'origin': Uri.base.origin,
          'url': Uri.base.toString(),
          'assets': _info('assets'),
          if(_info('deferred').isNotEmpty) 'deferred':jsonDecode(_info('deferred')),
          if(_info('catalog-assets').isNotEmpty) 'catalogAssets':_info('catalog-assets'),
          'scope': _info('scope'),
          'appView': _info('appview'),
          'oauthClientId': _info('oauth-client'),
          'realtimeOrigin': _info('realtime-origin'),
          for (final (key, attribute) in [
            ('matchUrl', 'match-url'),
            ('agent', 'agent'),
            ('worker', 'worker'),
          ])
            if (_info(attribute).isNotEmpty) key: _info(attribute),
          for (final area in storageAreas)
            area: [
              for (final entry in _entries(area).entries)
                [entry.key, entry.value],
            ],
        }).replaceAll('<', r'\u003c');
      final bootstrap = web.HTMLScriptElement()
        ..src = Uri.base.resolve(_info('frame-script')).toString()
        ..crossOrigin = 'anonymous';
      template.content
        ..appendChild(base)
        ..appendChild(options)
        ..appendChild(bootstrap);
      if (_info('startup').isNotEmpty) {
        final groups = jsonDecode(_info('startup')) as Map;
        final assets = Uri.parse(_info('assets'));
        for (final group in ['critical', 'preload']) {
          if (group == 'preload' && _saveData()) continue;
          for (final path
              in (groups[group] as List? ?? const []).cast<String>()) {
            final ext = path.split('.').last.toLowerCase();
            final link = web.HTMLLinkElement()
              ..href = assets.resolve(path).toString()
              ..rel = ext == 'mjs' ? 'modulepreload' : 'preload'
              ..as = switch (ext) {
                'js' || 'mjs' => 'script',
                'css' => 'style',
                'png' ||
                'jpg' ||
                'jpeg' ||
                'webp' ||
                'avif' ||
                'gif' => 'image',
                'woff' || 'woff2' => 'font',
                _ => 'fetch',
              };
            if (link.as == 'fetch' || link.as == 'font' || ext == 'mjs')
              link.crossOrigin = 'anonymous';
            link.setAttribute(
              'fetchpriority',
              group == 'critical' ? 'high' : 'low',
            );
            template.content.insertBefore(link, bootstrap);
          }
        }
      }
      // The parser runs the frame setup before any game scripts.
      frame.srcdoc = '<!doctype html>${template.innerHTML}$html'.toJS;
      // Preserve the historical shell metric. Games signal readiness separately.
      web.window.performance.mark('devolve.frameCreated');
      _telemetry?.loaded(entryMs: _nowMs() - entryStarted, loadMs: _nowMs());
    } catch (error) {
      // Entry fetch or shell setup failed. A failure already reported
      // (entry status) keeps its own category.
      if (_telemetry case final t? when !t.sentFailed) {
        t.failed(PlayFailureKind.shellSetup);
      }
      web.document.querySelector('main > output')!.textContent = error
          .toString();
    }
  }
}

class _DesignDock {
  _DesignDock(String relay) : _relay = Uri.parse(relay) {
    listen(_enter, 'click', (_) {
      _enter.disabled = true;
      _status.textContent = 'Entering Design Mode…';
      _port?.postMessage('enter'.toJS);
    });
    listen(_exit, 'click', (_) {
      _exit.disabled = true;
      _port?.postMessage('exit'.toJS);
    });
    listen(_panel.querySelector('#design-copy')!, 'click', (_) async {
      final command = _command.value;
      if (command.isEmpty) return;
      try {
        await web.window.navigator.clipboard.writeText(command).toDart;
        if (_command.value == command) _status.textContent = 'Copied.';
      } catch (_) {
        if (_command.value != command) return;
        _command.focus();
        _command.select();
        _status.textContent =
            'Command selected. Use your device’s Copy command.';
      }
    });
  }

  final Uri _relay;
  final _panel =
      web.document.querySelector('#design-mode')! as web.HTMLDetailsElement;
  late final _enter =
      _panel.querySelector('#design-enter')! as web.HTMLButtonElement;
  late final _exit =
      _panel.querySelector('#design-exit')! as web.HTMLButtonElement;
  late final _pairing =
      _panel.querySelector('#design-pairing')! as web.HTMLElement;
  late final _command =
      _panel.querySelector('textarea')! as web.HTMLTextAreaElement;
  late final _status = _panel.querySelector('output')!;
  web.MessagePort? _port;

  void connect(web.MessagePort port) {
    _port?.close();
    _port = port;
    _show();
    _panel.removeAttribute('hidden');
    listen(port, 'message', (raw) {
      if (_port != port) return;
      final message = (raw as web.MessageEvent).data;
      if (message.isA<JSString>()) {
        final state = (message as JSString).toDart;
        if (state == 'disconnected') _show(status: 'Disconnected.');
        if (state == 'error') _show(status: 'Design Mode could not start.');
        return;
      }
      final data = messageData(message);
      final url = data?['endpoint'];
      final bearer = data?['bearer'];
      final endpoint = url is String ? Uri.tryParse(url) : null;
      if (endpoint == null ||
          endpoint.scheme != 'https' ||
          endpoint.authority != _relay.authority ||
          !RegExp(
            r'^[a-zA-Z0-9.-]+(?::[0-9]+)?$',
          ).hasMatch(endpoint.authority) ||
          endpoint.hasQuery ||
          endpoint.hasFragment ||
          !RegExp(r'^/agent/mcp/[0-9a-f]{64}$').hasMatch(endpoint.path) ||
          bearer is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(bearer)) {
        _show(status: 'The pairing relay is unavailable.');
        port.postMessage('exit'.toJS);
        return;
      }

      _show(
        command:
            'DEVOLVE_AGENT_TOKEN="$bearer" codex --no-daemon '
            "-c 'mcp_servers.devolve.url=\"$endpoint\"' "
            "-c 'mcp_servers.devolve.bearer_token_env_var=\"DEVOLVE_AGENT_TOKEN\"' "
            "-c 'mcp_servers.devolve.required=true'",
        status: 'Paste the command in your terminal.',
      );
      _panel.open = true;
    });
    port.start();
  }

  void _show({String command = '', String status = ''}) {
    _enter.disabled = false;
    _enter.toggleAttribute('hidden', command.isNotEmpty);
    _exit.disabled = false;
    _pairing.toggleAttribute('hidden', command.isEmpty);
    _command.value = command;
    _status.textContent = status;
  }
}

void main() {
  if (Uri.base.path == '/oauth/callback') {
    completePlayerOAuthCallback();
    return;
  }
  if (!publishPlayerOAuthReturn()) unawaited(_Player().mount());
}
