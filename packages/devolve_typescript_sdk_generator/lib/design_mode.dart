part of 'api.dart';

@JS('Object.keys')
external JSArray<JSString> _objectKeys(JSObject obj);

DesignModeControllerRef _registerDesignMode(
  lf.Devolve sdk,
  DesignModeOptions options,
) {
  final tools = <lf.DesignTool>[];
  final rawTools = options.tools;
  if (rawTools != null) {
    final keys = _objectKeys(rawTools).toDart;
    for (final jsKey in keys) {
      final name = jsKey.toDart;
      final rawDef = rawTools[name];
      if (rawDef == null || !rawDef.isA<JSObject>()) continue;
      final def = DesignToolDef(rawDef as JSObject);
      final schema = def.inputSchema;
      tools.add(
        lf.DesignTool(
          name: name,
          description: def.description,
          inputSchema: schema == null
              ? const {'type': 'object', 'properties': <String, Object?>{}}
              : _map(schema),
          handler: (args) async {
            final raw = await _awaitJs(def.handler.call(null, _jsObject(args)));
            if (raw.isA<JSObject>() &&
                (raw as JSObject)['kind'] == 'devolve.design.png'.toJS) {
              final bytes = raw['bytes'];
              if (!bytes.isA<JSUint8Array>() ||
                  (bytes as JSUint8Array).toDart.length > 131072) {
                throw ArgumentError('Expected a PNG of at most 128 KiB');
              }
              return [
                lf.AgentToolContent.json(_fromJsValue(raw['metadata'])),
                lf.AgentToolContent.png(bytes.toDart),
              ];
            }
            return _fromJsValue(raw);
          },
        ),
      );
    }
  }

  final renderCb = options.render;
  final captureCb = options.captureViewport;
  final enterCb = options.onEnter;
  final exitCb = options.onExit;
  final statusCb = options.onStatus;
  final agentCb = options.onAgentConnected;
  final expiredCb = options.onExpired;

  final controller = sdk.registerDesignMode(
    label: options.label,
    instructions: options.instructions ?? '',
    version: options.version ?? '1.0.0',
    canvas: options.canvas,
    render: renderCb == null ? null : () => _awaitJs(renderCb.call(null)),
    captureViewport: captureCb == null
        ? null
        : () async {
            final raw = await _awaitJs(captureCb.call(null));
            if (raw == null || !raw.isA<JSUint8Array>()) {
              throw StateError('captureViewport must return a Uint8Array');
            }
            return (raw as JSUint8Array).toDart;
          },
    maxCaptureWidth: options.maxCaptureWidth ?? 1280,
    onEnter: enterCb == null ? null : () => _awaitJs(enterCb.call(null)),
    onExit: exitCb == null ? null : () => _awaitJs(exitCb.call(null)),
    tools: tools,
    relayOrigin: options.relayOrigin == null
        ? null
        : Uri.parse(options.relayOrigin!),
    onStatus: statusCb == null ? null : (s) => statusCb.call(null, s),
    onAgentConnected: agentCb == null ? null : (n) => agentCb.call(null, n),
    onExpired: expiredCb == null ? null : () => expiredCb.call(null),
  );
  return DesignModeControllerRef(
    createJSInteropWrapper(DesignModeController(controller)),
  );
}

AgentPairing _agentPairing(lf.AgentPairing pairing) => AgentPairing(
  _jsObject({
    'endpoint': pairing.endpoint.toString(),
    'bearer': pairing.bearer,
    'id': pairing.id,
    'prompt': pairing.prompt,
    'claudeCommand': pairing.claudeCommand,
    'codexCommand': pairing.codexCommand,
    'mcpConfigJson': pairing.mcpConfigJson,
  }),
);

@JSExport()
class DesignModeController {
  DesignModeController(this._controller);
  final lf.DesignModeController _controller;

  bool get active => _controller.active;
  AgentPairing? get pairing {
    final current = _controller.pairing;
    return current == null ? null : _agentPairing(current);
  }

  JSPromise<AgentPairing> enter() =>
      _promise(() async => _agentPairing(await _controller.enter()));

  JSPromise<JSAny?> exit() => _promise(() async {
    await _controller.exit();
    return null;
  });
}
