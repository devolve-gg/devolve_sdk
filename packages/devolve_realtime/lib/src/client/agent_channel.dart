import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'connection.dart';
import 'endpoint_policy.dart';
import 'websocket.dart';

/// A content item returned by an [AgentTool] handler to the paired console
/// agent over MCP (either text/JSON or an inline image such as a viewport PNG).
final class AgentToolContent {
  const AgentToolContent._(this._wire);

  factory AgentToolContent.text(String text) =>
      AgentToolContent._({'type': 'text', 'text': text});

  factory AgentToolContent.json(Object? value) =>
      AgentToolContent.text(jsonEncode(value));

  factory AgentToolContent.image(Uint8List bytes, {required String mimeType}) =>
      AgentToolContent._({
        'type': 'image',
        'data': base64Encode(bytes),
        'mimeType': mimeType,
      });

  factory AgentToolContent.png(Uint8List bytes) =>
      AgentToolContent.image(bytes, mimeType: 'image/png');

  final Map<String, Object?> _wire;

  Map<String, Object?> toJson() => Map<String, Object?>.of(_wire);
}

/// A single MCP tool exposed by a running game tab in Design Mode.
final class AgentTool {
  const AgentTool({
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
  final FutureOr<List<AgentToolContent>> Function(Map<String, dynamic> args)
  handler;

  Map<String, Object?> toSpecJson() => {
    'name': name,
    'description': description,
    'inputSchema': inputSchema,
  };
}

/// Active pairing details handed to the player's local console agent harness.
final class AgentPairing {
  const AgentPairing({
    required this.endpoint,
    required this.bearer,
    required this.id,
    required this.prompt,
    required this.claudeCommand,
    required this.codexCommand,
    required this.mcpConfigJson,
  });

  /// Streamable HTTP MCP endpoint (`https://<relay>/agent/mcp/<id>`).
  final Uri endpoint;

  /// Bearer token (`sha256(tabKey)`) for `Authorization: Bearer <bearer>`.
  final String bearer;

  /// Public session ID (`sha256(bearer)`).
  final String id;

  /// Ready-to-paste instructions for DeepSeek Harness, Codex, Antigravity, etc.
  final String prompt;

  /// Ready-to-run Claude Code CLI command to register this MCP server.
  final String claudeCommand;

  /// Ready-to-run Codex CLI command to start a session paired to this tab.
  final String codexCommand;

  /// Standard `mcpServers` JSON snippet for generic Streamable HTTP MCP clients.
  final String mcpConfigJson;
}

typedef AgentSocketConnector =
    Future<GameConnection> Function(Uri uri, {Iterable<String>? protocols});

/// Browser-safe client half of the game-agnostic Devolve MCP pairing relay.
///
/// Only the game tab knows `tabKey`. The local console agent receives
/// `bearer = sha256(tabKey)` and can only invoke the [tools] registered by this
/// tab while the pairing is active. Closing the tab or calling [stop] revokes
/// access immediately.
class AgentChannel {
  AgentChannel({
    required this.serverName,
    required this.tools,
    this.version = '1.0.0',
    this.instructions = '',
    this.onStatus,
    this.onAgentConnected,
    this.onExpired,
    Iterable<String> allowedRelayOrigins = const [],
    AgentSocketConnector? connectSocket,
  }) : _policy = RealtimeEndpointPolicy(allowedRelayOrigins),
       _connectSocket = connectSocket ?? WebSocketGameConnection.connect,
       _toolsByName = {for (final tool in tools) tool.name: tool};

  static const protocol = 'devolve-agent-v1';

  final String serverName;
  final String version;
  final String instructions;
  final List<AgentTool> tools;
  final void Function(String status)? onStatus;
  final void Function(String agentName)? onAgentConnected;
  final void Function()? onExpired;
  final RealtimeEndpointPolicy _policy;
  final AgentSocketConnector _connectSocket;
  final Map<String, AgentTool> _toolsByName;

  String? _tabKey;
  Timer? _retry;
  GameConnection? _connection;
  StreamSubscription<dynamic>? _subscription;

  bool get active => _tabKey != null;

  /// Starts a fresh pairing against [relayOrigin] (e.g. `https://realtime.devolve.gg`)
  /// and returns the [AgentPairing] details to display or copy to clipboard.
  AgentPairing start(Uri relayOrigin) {
    final base = _validatedRelayOrigin(relayOrigin);
    _policy.requireTrusted(base);
    stop();
    final random = Random.secure();
    final tabKey = List.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final bearer = _sha256Hex(tabKey);
    final id = _sha256Hex(bearer);
    _tabKey = tabKey;

    final backhaulUri = base
        .resolve('agent/backhaul/$id')
        .replace(
          scheme: base.scheme == 'https' || base.scheme == 'wss' ? 'wss' : 'ws',
        );
    final endpoint = base.resolve('agent/mcp/$id');

    unawaited(_dial(tabKey, backhaulUri, attempt: 0, isInitial: true));

    final safeName = _safeServerId(serverName);
    final displayServerName = _sanitizePromptLabel(serverName, safeName);
    final claudeCommand =
        'claude mcp add --transport http $safeName "$endpoint" '
        '--header "Authorization: Bearer $bearer"';
    final codexCommand =
        'DEVOLVE_AGENT_TOKEN="$bearer" codex --no-daemon '
        '-c \'mcp_servers.$safeName.url="$endpoint"\' '
        '-c \'mcp_servers.$safeName.bearer_token_env_var="DEVOLVE_AGENT_TOKEN"\' '
        '-c \'mcp_servers.$safeName.required=true\'';
    final mcpConfigJson = const JsonEncoder.withIndent('  ').convert({
      'mcpServers': {
        safeName: {
          'type': 'http',
          'url': endpoint.toString(),
          'headers': {'Authorization': 'Bearer $bearer'},
        },
      },
    });

    final prompt =
        '''Connect to $displayServerName using MCP over Streamable HTTP.
Endpoint: $endpoint
Authorization: Bearer $bearer

Send that header only to this endpoint.
While working, call refresh_pairing on connection and again at its refreshAt time. Keep using the same bearer. Stop renewing when finished. If the pairing expires, ask me to pair again.''';

    return AgentPairing(
      endpoint: endpoint,
      bearer: bearer,
      id: id,
      prompt: prompt,
      claudeCommand: claudeCommand,
      codexCommand: codexCommand,
      mcpConfigJson: mcpConfigJson,
    );
  }

  Future<void> _dial(
    String tabKey,
    Uri backhaulUri, {
    required int attempt,
    required bool isInitial,
  }) async {
    if (_tabKey != tabKey) return;
    onStatus?.call(attempt == 0 ? 'Connecting…' : 'Reconnecting…');
    GameConnection? connection;
    var expired = false;
    try {
      _policy.requireTrusted(backhaulUri);
      connection = await _connectSocket(
        backhaulUri.replace(queryParameters: {'start': isInitial ? '1' : '0'}),
        protocols: [protocol, tabKey],
      );
      if (_tabKey != tabKey) {
        await connection.close(1000, 'Cancelled');
        return;
      }
      _connection = connection;

      connection.send(
        utf8.encode(
          jsonEncode({
            'type': 'register',
            'serverName': serverName,
            'version': version,
            'instructions': instructions,
            'tools': [for (final tool in tools) tool.toSpecJson()],
          }),
        ),
      );

      final done = Completer<void>();
      _subscription = connection.messages.listen(
        (frame) {
          if (_tabKey != tabKey) return;
          final Object? decoded;
          try {
            decoded = jsonDecode(utf8.decode(frame));
          } catch (_) {
            return;
          }
          if (decoded is! Map<String, dynamic>) return;
          switch (decoded['type']) {
            case 'registered':
              isInitial = false;
              attempt = 0;
              onStatus?.call('Listening for your agent.');
            case 'agent':
              final name = decoded['name'];
              if (name is String && name.isNotEmpty) {
                onStatus?.call('$name connected.');
                onAgentConnected?.call(name);
              }
            case 'expired':
              expired = true;
              stop();
              onExpired?.call();
            case 'call':
              unawaited(_handleCall(connection!, decoded));
          }
        },
        onError: (_) {
          if (!done.isCompleted) done.complete();
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await done.future;
    } catch (_) {
      // Never surface the tabKey in connection error text.
    } finally {
      if (identical(connection, _connection)) {
        _connection = null;
        _subscription = null;
      }
      await connection?.close().catchError((_) {});
      if (!expired && _tabKey == tabKey) {
        onStatus?.call('Relay unreachable. Reconnecting…');
        _retry = Timer(
          Duration(seconds: 1 << min(attempt, 4)),
          () => unawaited(
            _dial(
              tabKey,
              backhaulUri,
              attempt: attempt + 1,
              isInitial: isInitial,
            ),
          ),
        );
      }
    }
  }

  Future<void> _handleCall(
    GameConnection connection,
    Map<String, dynamic> frame,
  ) async {
    final callId = frame['id'];
    final toolName = frame['tool'];
    if (callId is! String || toolName is! String) return;
    if (!identical(connection, _connection)) return;

    final tool = _toolsByName[toolName];
    if (tool == null) {
      _sendReply(connection, {
        'type': 'reply',
        'id': callId,
        'ok': false,
        'error': 'Unknown tool: $toolName',
      });
      return;
    }

    final args = frame['args'] is Map<String, dynamic>
        ? frame['args'] as Map<String, dynamic>
        : const <String, dynamic>{};

    try {
      final content = await tool.handler(args);
      _sendReply(connection, {
        'type': 'reply',
        'id': callId,
        'ok': true,
        'content': [for (final item in content) item.toJson()],
      });
    } on FormatException catch (error) {
      _sendReply(connection, {
        'type': 'reply',
        'id': callId,
        'ok': false,
        'error': error.message,
      });
    } on StateError catch (error) {
      _sendReply(connection, {
        'type': 'reply',
        'id': callId,
        'ok': false,
        'error': error.message,
      });
    } catch (_) {
      _sendReply(connection, {
        'type': 'reply',
        'id': callId,
        'ok': false,
        'error': 'The editor could not complete this tool call.',
      });
    }
  }

  void _sendReply(GameConnection connection, Map<String, Object?> payload) {
    if (!identical(connection, _connection) || !connection.open) return;
    try {
      connection.send(utf8.encode(jsonEncode(payload)));
    } catch (_) {
      // Tab or socket closed while sending.
    }
  }

  /// Respond to a challenge received on this player's authenticated game
  /// connection. Only the game server observes whether verification succeeded.
  void provePlayerSession(String nonce) {
    final connection = _connection;
    if (connection == null || !connection.open) {
      throw StateError('Pairing is disconnected');
    }
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(nonce)) {
      throw ArgumentError('Invalid pairing challenge');
    }
    connection.send(
      utf8.encode(jsonEncode({'type': 'prove-player', 'nonce': nonce})),
    );
  }

  /// Disconnects from the relay and immediately revokes the active pairing.
  void stop() {
    _tabKey = null;
    _retry?.cancel();
    _retry = null;
    final sub = _subscription;
    _subscription = null;
    unawaited(sub?.cancel());
    final connection = _connection;
    _connection = null;
    unawaited(
      connection?.close(1000, 'Disconnected by player').catchError((_) {}),
    );
  }

  static final _safeOriginHost = RegExp(r'^[a-zA-Z0-9._-]+$|^[0-9a-fA-F:]+$');

  static Uri _validatedRelayOrigin(Uri origin) {
    final scheme = origin.scheme.toLowerCase();
    if ((scheme != 'http' && scheme != 'https') ||
        origin.host.isEmpty ||
        origin.userInfo.isNotEmpty ||
        (origin.path.isNotEmpty && origin.path != '/') ||
        origin.hasQuery ||
        origin.hasFragment ||
        !_safeOriginHost.hasMatch(origin.host)) {
      throw ArgumentError.value(
        origin,
        'relayOrigin',
        'must be an http(s)://host[:port] origin without credentials or metacharacters',
      );
    }
    return Uri(
      scheme: scheme,
      host: origin.host,
      port: origin.hasPort ? origin.port : null,
      path: '/',
    );
  }

  static String _sanitizePromptLabel(String raw, String fallback) {
    final cleaned = raw
        .replaceAll(
          RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]'),
          ' ',
        )
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty) return fallback;
    return cleaned.length <= 48 ? cleaned : cleaned.substring(0, 48);
  }

  static String _safeServerId(String raw) {
    final cleaned = raw
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    return cleaned.isEmpty ? 'devolve_game' : cleaned;
  }

  static String _sha256Hex(String value) =>
      sha256.convert(utf8.encode(value)).toString();
}
