import 'dart:async';
import 'dart:typed_data';

import 'package:devolve_realtime/client.dart';

import 'canvas_capture.dart'
    if (dart.library.js_interop) 'canvas_capture_web.dart';

/// A single MCP tool exposed by a game tab while in Design Mode.
///
/// [handler] receives plain JSON arguments and may return any JSON-encodable
/// value (Map, List, primitive), a [String], an [AgentToolContent], or a
/// `List<AgentToolContent>`.
final class DesignTool {
  const DesignTool({
    required this.name,
    required this.description,
    required this.handler,
    this.inputSchema = const {
      'type': 'object',
      'properties': <String, Object?>{},
    },
  });

  final String name;
  final String description;
  final Map<String, Object?> inputSchema;
  final FutureOr<Object?> Function(Map<String, dynamic> args) handler;

  AgentTool toAgentTool() => AgentTool(
    name: name,
    description: description,
    inputSchema: inputSchema,
    handler: (args) async {
      final result = await handler(args);
      if (result is List<AgentToolContent>) return result;
      if (result is AgentToolContent) return [result];
      if (result is String) return [AgentToolContent.text(result)];
      return [AgentToolContent.json(result)];
    },
  );
}

/// Manages a game's Design Mode lifecycle and MCP pairing channel.
final class DesignModeController {
  DesignModeController({
    required this.label,
    required this.relayOrigin,
    this.instructions = '',
    this.version = '1.0.0',
    this.canvas,
    this.render,
    this.captureViewport,
    this.maxCaptureWidth = 1280,
    this.onEnter,
    this.onExit,
    this.tools = const [],
    this.onStatus,
    this.onAgentConnected,
    this.onExpired,
    this.onPairingChanged,
    this.connectSocket,
  });

  final String label;
  final Uri relayOrigin;
  final String instructions;
  final String version;
  final Object? canvas;
  final FutureOr<void> Function()? render;
  final FutureOr<Uint8List> Function()? captureViewport;
  final int maxCaptureWidth;
  final FutureOr<void> Function()? onEnter;
  final FutureOr<void> Function()? onExit;
  final List<DesignTool> tools;
  final void Function(String status)? onStatus;
  final void Function(String agentName)? onAgentConnected;
  final void Function()? onExpired;
  final void Function(AgentPairing? pairing)? onPairingChanged;
  final AgentSocketConnector? connectSocket;

  AgentChannel? _channel;
  AgentPairing? _pairing;
  Future<AgentPairing>? _entering;
  int _generation = 0;

  bool get active => _channel?.active ?? false;
  AgentPairing? get pairing => _pairing;

  /// Builds the full list of MCP tools exposed while Design Mode is active,
  /// including the automatic `capture_viewport` tool when [canvas] or
  /// [captureViewport] is provided.
  List<AgentTool> buildAgentTools() {
    final result = <AgentTool>[for (final tool in tools) tool.toAgentTool()];
    final names = <String>{};
    for (final tool in result) {
      if (!names.add(tool.name)) {
        throw ArgumentError('Duplicate Design Mode tool: ${tool.name}');
      }
    }
    final hasCustomCapture = result.any((t) => t.name == 'capture_viewport');
    if (!hasCustomCapture && (canvas != null || captureViewport != null)) {
      result.add(
        AgentTool(
          name: 'capture_viewport',
          description:
              'Capture a PNG screenshot of the active Design Mode viewport.',
          inputSchema: const {
            'type': 'object',
            'properties': <String, Object?>{},
          },
          handler: (_) async {
            if (render != null) await render!();
            final bytes = captureViewport != null
                ? await captureViewport!()
                : captureCanvasPng(canvas!, maxWidth: maxCaptureWidth);
            return [AgentToolContent.png(bytes)];
          },
        ),
      );
    }
    return result;
  }

  /// Enters Design Mode, invokes [onEnter], opens the outbound MCP relay
  /// backhaul, and returns the temporary [AgentPairing] credentials.
  Future<AgentPairing> enter() => _entering ??= _enter().whenComplete(() {
    _entering = null;
  });

  Future<AgentPairing> _enter() async {
    final generation = ++_generation;
    await _disconnect();
    if (generation != _generation) throw StateError('Design Mode was closed.');
    final agentTools = buildAgentTools();
    await onEnter?.call();
    if (generation != _generation) {
      await onExit?.call();
      throw StateError('Design Mode was closed.');
    }
    final channel = AgentChannel(
      serverName: label,
      version: version,
      instructions: instructions,
      tools: agentTools,
      onStatus: onStatus,
      onAgentConnected: onAgentConnected,
      onExpired: () {
        _channel = null;
        _pairing = null;
        onPairingChanged?.call(null);
        unawaited(Future<void>.sync(() => onExit?.call()));
        onExpired?.call();
      },
      allowedRelayOrigins: [relayOrigin.origin],
      connectSocket: connectSocket,
    );
    try {
      final pairing = channel.start(relayOrigin);
      _channel = channel;
      _pairing = pairing;
      onPairingChanged?.call(pairing);
      return pairing;
    } catch (_) {
      channel.stop();
      await onExit?.call();
      rethrow;
    }
  }

  /// Exits Design Mode, closes the relay socket immediately (revoking the MCP
  /// endpoint), and invokes [onExit].
  Future<void> exit() {
    _generation++;
    return _disconnect();
  }

  Future<void> _disconnect() async {
    final channel = _channel;
    final wasActive = channel != null || _pairing != null;
    _channel = null;
    _pairing = null;
    channel?.stop();
    if (wasActive) {
      onPairingChanged?.call(null);
      await onExit?.call();
    }
  }
}
