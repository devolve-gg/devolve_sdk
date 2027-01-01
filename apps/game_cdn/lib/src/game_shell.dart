import 'dart:convert';
import 'dart:js_interop';

import 'package:devolve_atproto/player_service_auth.dart';

import 'devolve_hosting.dart';
import 'package:web/web.dart' as web;

const _escape = HtmlEscape(
  HtmlEscapeMode(escapeLtGt: true, escapeQuot: true, escapeApos: true),
);

String _html(Object? value) => _escape.convert(value?.toString() ?? '');

const _shellStyles = '''
:root {
  --bg: #0c1017;
  --bg-deep: #080b11;
  --surface: #131923;
  --border: #283344;
  --border-hi: #3b495e;
  --orange: #ff6a1a;
  --orange-grad: linear-gradient(180deg, #ff8c38 0%, #f5580f 52%, #cc3304 100%);
  --orange-grad-hover: linear-gradient(180deg, #ffa354 0%, #ff6b21 52%, #e04109 100%);
  --text: #f3f6fb;
  --muted: #8d9bb0;
  --cad-cut: polygon(8px 0, 100% 0, 100% calc(100% - 8px), calc(100% - 8px) 100%, 0 100%, 0 8px);
  --cad-cut-sm: polygon(6px 0, 100% 0, 100% calc(100% - 6px), calc(100% - 6px) 100%, 0 100%, 0 6px);
}
* { box-sizing: border-box }
body {
  margin: 0;
  background: #0a0e15;
  color: var(--text);
  font-family: Inter, system-ui, -apple-system, sans-serif;
  font-size: 13px;
  line-height: 1.45;
}
iframe { position: fixed; inset: 0; width: 100%; height: 100%; border: 0 }
main > output { position: relative }
.dv-dock {
  position: fixed;
  bottom: 16px;
  z-index: 2;
  max-width: min(336px, calc(100vw - 32px));
  max-height: calc(100vh - 32px);
  overflow-y: auto;
  background: rgba(12, 16, 23, 0.94);
  backdrop-filter: blur(8px);
  color: var(--text);
  border: 1px solid var(--border);
  clip-path: var(--cad-cut);
  box-shadow: 0 10px 24px rgba(0, 0, 0, 0.42);
  transition: opacity 160ms ease, background-color 160ms ease;
}
.dv-dock:not([open]) {
  border: 0;
  box-shadow: none;
  background: rgba(12, 16, 23, 0.72);
  opacity: 0.2;
}
.dv-dock:not([open]):hover,
.dv-dock:not([open]):focus-within {
  opacity: 1;
  background: rgba(12, 16, 23, 0.94);
}
.dv-dock-left { left: 16px; z-index: 3 }
.dv-dock-right { right: 16px; z-index: 2 }
.dv-dock > summary {
  list-style: none;
  cursor: pointer;
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 10px;
  padding: 10px 16px;
  font-family: "IBM Plex Mono", ui-monospace, Menlo, Consolas, monospace;
  font-weight: 600;
  font-size: 10.5px;
  letter-spacing: 0.08em;
  text-transform: uppercase;
  color: #dce5f2;
  user-select: none;
}
.dv-dock > summary::-webkit-details-marker { display: none }
.dv-dock:not([open]):hover > summary { color: var(--text) }
.dv-dock[open] > summary {
  border-bottom: 1px solid #1e2838;
  color: var(--text);
  font-weight: 700;
}
.dv-dock[open] > :not(summary) { margin: 12px 16px }
.dv-dock form { display: flex; flex-direction: column; gap: 8px }
.dv-dock label {
  display: flex;
  flex-direction: column;
  gap: 6px;
  font-size: 11px;
  font-weight: 500;
  color: var(--muted);
}
.dv-dock label:has(input[type="checkbox"]) {
  flex-direction: row;
  align-items: flex-start;
  gap: 8px;
}
.dv-dock input:not([type="checkbox"]),
.dv-dock select,
.dv-dock textarea {
  width: 100%;
  padding: 9px 10px;
  background: var(--bg-deep);
  color: #d8e0ee;
  border: 1px solid #1f293a;
  border-radius: 0;
  font: 400 11px/1.55 "IBM Plex Mono", ui-monospace, Menlo, Consolas, monospace;
}
.dv-dock textarea { min-height: 80px; resize: vertical }
.dv-dock button {
  display: inline-flex;
  align-items: center;
  justify-content: center;
  width: 100%;
  min-height: 34px;
  padding: 7px 12px;
  border: 0;
  clip-path: var(--cad-cut-sm);
  box-shadow: inset 0 0 0 1px var(--border-hi);
  background: var(--surface);
  color: #9ca8bc;
  font: 600 10.5px/1.2 "IBM Plex Mono", ui-monospace, Menlo, Consolas, monospace;
  letter-spacing: 0.08em;
  text-transform: uppercase;
  cursor: pointer;
}
.dv-dock button:hover { color: var(--text); background: #1a2333 }
.dv-dock form button:not([type]),
.dv-dock form button[type="submit"],
.dv-dock-right > button,
#design-copy,
#agent-instructions > button {
  background: var(--orange-grad);
  box-shadow: none;
  color: #ffffff;
  font-weight: 700;
}
.dv-dock form button:not([type]):hover,
.dv-dock form button[type="submit"]:hover,
.dv-dock-right > button:hover,
#design-copy:hover,
#agent-instructions > button:hover {
  background: var(--orange-grad-hover);
  color: #ffffff;
}
.dv-dock button + button { margin-top: 8px }
.dv-dock p { margin: 8px 0; font-size: 12px; color: var(--muted) }
.dv-dock output {
  display: block;
  min-height: 0;
  font: 500 10.5px/1.4 "IBM Plex Mono", ui-monospace, Menlo, Consolas, monospace;
  color: #9ca8bc;
}
.dv-dock output:empty { display: none }
.dv-dock :focus-visible { outline: 2px solid var(--orange); outline-offset: 2px }
[hidden] { display: none !important }
''';

web.Response gameShell(HostJson settings) {
  final agent = hostObject(settings['agent']);
  final publisherOrigin = httpsOrigin(
    settings['publisherOrigin'] as String?,
    allowPath: true,
  )?.origin;
  final realtimeOrigin =
      settings['realtime-origin'] ?? 'https://realtime.devolve.gg';
  final socketOrigins = [
    if (httpsOrigin(settings['roomOrigin'] as String?) case final room?)
      ' wss://${room.authority}/wasm/',
    if (httpsOrigin(realtimeOrigin as String?) case final realtime?)
      for (final path in ['play/', 'relay/', 'physics/', 'agent/backhaul/'])
        ' wss://${realtime.authority}/$path',
  ].join();
  final frameAncestors = publisherOrigin == null
      ? "frame-ancestors 'none'"
      : "frame-ancestors 'self' $publisherOrigin";
  final version = settings['playerVersion'];
  final query = version is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(version)
      ? '?v=$version'
      : '';
  final attributes = {
    'frame-script': '/player-frame.js$query',
    for (final name in [
      'entry',
      'startup',
      'catalog-assets',
      'deferred',
      'assets',
      'worker',
      'scope',
      'appview',
      'oauth-client',
    ])
      name: settings[name],
    'realtime-origin': realtimeOrigin,
    'agent': agent?['url'],
    'match-url': settings['matchUrl'],
    // What the shell reports for play analytics. Null on routes that are
    // not a published catalog launch, and the shell sends nothing then.
    'game': settings['game'],
    'build-cid': settings['buildCid'],
  };
  // An absent value is omitted, not rendered as "null": the shell treats
  // a non-empty attribute as present.
  final data = attributes.entries
      .where((entry) => entry.value != null)
      .map((entry) => ' data-${entry.key}="${_html(entry.value)}"')
      .join();
  final content = [
    '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'
        '<meta name="robots" content="noindex"><link rel="icon" href="data:,">'
        '<meta name="theme-color" content="#0c1017">'
        '<title>Play · Devolve</title><style>$_shellStyles</style>'
        '<link rel="preload" as="fetch" href="${_html(settings['entry'])}" crossorigin="anonymous">'
        '<script src="/player.js$query" defer></script></head><body><main$data>',
    '<details id="design-mode" class="dv-dock dv-dock-right" hidden>'
        '<summary>Craft with Agent</summary><button id="design-enter" type="button">Enter Design Mode</button>'
        '<div id="design-pairing" hidden><label>Codex MCP command<textarea readonly spellcheck="false"></textarea></label>'
        '<button id="design-copy" type="button">Copy MCP command</button>'
        '<button id="design-exit" type="button">Disconnect</button></div>'
        '<output role="status"></output></details>',
    if (agent != null)
      '<details id="agent-instructions" class="dv-dock dv-dock-left"><summary>${_html(agent['label'])}</summary>'
          '<label>Paste into your agent<textarea readonly></textarea></label><button type="button">Copy instructions</button><output role="status"></output></details>',
    '<iframe title="Game" allow="cross-origin-isolated; fullscreen; autoplay; gamepad" sandbox="allow-scripts allow-pointer-lock allow-downloads"></iframe>'
        '<output></output></main></body></html>',
  ];
  return web.Response(
    settings['requestMethod'] == 'HEAD' ? null : content.join().toJS,
    responseOptions(200, {
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'no-store',
      'Referrer-Policy': 'no-referrer',
      'X-Content-Type-Options': 'nosniff',
      'X-Robots-Tag': 'noindex, nofollow',
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
      'Cross-Origin-Resource-Policy': 'cross-origin',
      // The opaque game frame inherits this policy. Emscripten can load its
      // bootstrap and start pthread workers from blobs created in that frame.
      'Content-Security-Policy':
          "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; "
          "script-src-elem 'self' blob:; worker-src 'self' blob:; "
          "style-src 'self' 'unsafe-inline'; font-src 'self'; "
          "img-src 'self' data: https:; "
          "connect-src 'self' https:$socketOrigins; frame-src 'self' https:; "
          "object-src 'none'; $frameAncestors; form-action 'none'",
      'Permissions-Policy': 'cross-origin-isolated=*',
    }),
  );
}

web.Response playerOAuthMetadata(
  Uri client,
  Uri appView,
  String name,
  List<String> collections,
  String method,
) {
  final metadata = jsonEncode({
    'client_id': client.toString(),
    'client_name': name,
    'client_uri': client.resolve('./').toString(),
    'application_type': 'web',
    'redirect_uris': [client.resolve(playerOAuthCallbackPath).toString()],
    'grant_types': ['authorization_code', 'refresh_token'],
    'response_types': ['code'],
    'token_endpoint_auth_method': 'none',
    'dpop_bound_access_tokens': true,
    'scope': [
      ...playerRepositoryScopes(collections),
      playerSessionScope(appView),
    ].join(' '),
  });
  return web.Response(
    method == 'HEAD' ? null : metadata.toJS,
    responseOptions(200, {
      'Content-Type': 'application/json',
      'Cache-Control': 'no-store',
      'Access-Control-Allow-Origin': '*',
      'X-Content-Type-Options': 'nosniff',
    }),
  );
}

web.Response playerOAuthCallback(String method) => web.Response(
  method == 'HEAD'
      ? null
      : ('<!doctype html><meta charset="utf-8">'
                '<title>Player sign-in</title><p>Return to the game to continue.</p>'
                '<script src="/player.js" defer></script>')
            .toJS,
  responseOptions(200, {
    'Content-Type': 'text/html; charset=utf-8',
    'Cache-Control': 'no-store',
    'Referrer-Policy': 'no-referrer',
    'X-Content-Type-Options': 'nosniff',
    'Cross-Origin-Opener-Policy': 'same-origin',
    'Content-Security-Policy':
        "default-src 'none'; script-src 'self'; frame-ancestors 'none'",
  }),
);
