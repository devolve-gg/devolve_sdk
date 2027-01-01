import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'bounded_websocket.dart';
import 'listener_gates.dart';

/// A one-use challenge for a game-authenticated player session. Send only the
/// nonce to the player over their authenticated game connection.
final class PairingChallenge {
  PairingChallenge._(this.nonce, this._deadline);
  final String nonce;
  final DateTime _deadline;
  final _result = Completer<VerifiedAgentPairing?>();
  Timer? _timer;

  /// Null if the challenge expired or the original tab disconnected.
  Future<VerifiedAgentPairing?> get verified => _result.future;

  void _finish(VerifiedAgentPairing? result) {
    _timer?.cancel();
    _result.complete(result);
  }
}

/// Evidence that a particular connected tab proved control for this session.
final class VerifiedAgentPairing {
  VerifiedAgentPairing._(
    this.pairingId,
    this.connectionId,
    this.playerSessionId,
    this._live,
  );
  final String pairingId;
  final String connectionId;
  final String playerSessionId;
  bool Function()? _live;
  final _ended = Completer<void>();

  bool get isLive => _live?.call() ?? false;
  Future<void> get disconnected => _ended.future;

  void _revoke() {
    _live = null;
    _ended.complete();
  }
}

/// Stateless-storage, RAM-only MCP pairing relay that connects a player's
/// browser tab (Design Mode) to their local console agent harness over
/// Streamable HTTP MCP.
///
/// Mounted on `apps/multiplayer_runtime` alongside `/play/*`:
/// - `GET /agent/backhaul/<id>` — WebSocket from the browser tab, authenticated
///   via subprotocol `["devolve-agent-v1", "<tabKey>"]` where
///   `sha256(sha256(tabKey)) == id`.
/// - `POST /agent/mcp/<id>` — Streamable HTTP MCP JSON-RPC 2.0 endpoint for
///   the local agent harness, authenticated via `Authorization: Bearer <bearer>`
///   where `sha256(bearer) == id`.
///
/// The relay is completely game-agnostic: after connecting, the browser tab
/// sends a `register` frame declaring its `serverName`, `instructions`, and
/// JSON-Schema `tools`. The relay injects `refresh_pairing` automatically.
class AgentRelay {
  AgentRelay({
    List<String> allowedOrigins = const [],
    this.trustedProxies = const {},
    this.maxPairings = 256,
    this.maxPairingsPerIp = 4,
    this.maxPendingCalls = 8,
    this.maxToolsPerTab = 32,
    this.maxRequestBytes = 4 * 1024 * 1024,
    this.leaseDuration = const Duration(minutes: 30),
    this.maxLifetime = const Duration(hours: 4),
    this.callTimeout = const Duration(seconds: 30),
    int connectionsPerIpPerMinute = 60,
    int mcpRequestsPerIpPerMinute = 120,
    DateTime Function()? clock,
  }) : originGate = OriginGate(allowedOrigins),
       throttle = IpThrottle(maxPerWindow: connectionsPerIpPerMinute),
       mcpThrottle = IpThrottle(maxPerWindow: mcpRequestsPerIpPerMinute),
       _clock = clock ?? DateTime.now;

  static const protocol = 'devolve-agent-v1';
  static const defaultMcpProtocolVersion = '2025-03-26';
  static const _maxRegisterBytes = 64 * 1024;
  static const _renewalInstructions =
      'While working, call refresh_pairing on connection and again at the '
      'returned refreshAt time. If refreshAt is null, ask the player to pair '
      'again at expiresAt. Stop renewing when finished.';

  static final _hex64 = RegExp(r'^[a-f0-9]{64}$');
  static final _toolName = RegExp(r'^[a-zA-Z0-9_.-]{1,64}$');
  static final _random = Random.secure();

  final OriginGate originGate;
  final Set<String> trustedProxies;
  final int maxPairings;
  final int maxPairingsPerIp;
  final int maxPendingCalls;
  final int maxToolsPerTab;
  final int maxRequestBytes;
  final Duration leaseDuration;
  final Duration maxLifetime;
  final Duration callTimeout;
  final IpThrottle throttle;
  final IpThrottle mcpThrottle;
  final DateTime Function() _clock;

  final Map<String, _AgentPairing> _pairings = {};
  final Set<String> _expiredIds = {};
  var _closed = false;

  int get activePairingCount => _pairings.length;

  /// Call after the game authenticates the requesting player. The session ID
  /// is a server-side identifier. The public pairing ID alone proves nothing.
  PairingChallenge? challengePlayer({
    required String pairingId,
    required String playerSessionId,
  }) {
    final now = _clock();
    final pairing = _activePairing(pairingId, now);
    if (_closed ||
        playerSessionId.isEmpty ||
        pairing == null ||
        pairing.socket?.readyState != WebSocket.open ||
        pairing.verified != null) {
      return null;
    }

    final pending = pairing.challenges[playerSessionId];
    if (pending != null && now.isBefore(pending._deadline)) return pending;
    if (pending != null) {
      pairing.challenges.remove(playerSessionId)!._finish(null);
    }
    if (pairing.challenges.length >= 8) return null;
    final deadline = now.add(const Duration(seconds: 30));
    final challenge = PairingChallenge._(_randomHex(32), deadline);
    pairing.challenges[playerSessionId] = challenge;
    challenge._timer = Timer(deadline.difference(now), () {
      pairing.challenges.remove(playerSessionId);
      challenge._finish(null);
    });
    return challenge;
  }

  void _provePlayer(_AgentPairing pairing, WebSocket socket, Object? nonce) {
    if (nonce is! String || !_hex64.hasMatch(nonce) || pairing.verified != null) {
      return;
    }
    final now = _clock();
    if (!identical(_activePairing(pairing.id, now), pairing)) return;
    for (final entry in pairing.challenges.entries) {
      final challenge = entry.value;
      if (!_constantTimeEquals(challenge.nonce, nonce)) continue;
      pairing.challenges.remove(entry.key);
      if (!now.isBefore(challenge._deadline)) {
        challenge._finish(null);
        return;
      }
      final proof = VerifiedAgentPairing._(
        pairing.id,
        pairing.connectionId,
        entry.key,
        () =>
            !_closed &&
            identical(pairing.socket, socket) &&
            socket.readyState == WebSocket.open &&
            _clock().isBefore(pairing.expiresAt),
      );
      pairing.verified = proof;
      challenge._finish(proof);
      pairing.clearChallenges();
      return;
    }
  }

  /// Handles `/agent/backhaul/<id>` and `/agent/mcp/<id>`.
  /// Returns `false` if the request path is not under `/agent/`.
  Future<bool> handle(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    if (segments.isEmpty || segments.first != 'agent') return false;

    if (segments.length != 3) {
      await _text(request.response, HttpStatus.notFound, 'Unknown agent route');
      return true;
    }

    final route = segments[1];
    final id = segments[2];
    if (!_hex64.hasMatch(id)) {
      await _text(request.response, HttpStatus.notFound, 'Invalid session id');
      return true;
    }

    if (route == 'backhaul') {
      await _handleBackhaul(request, id);
      return true;
    }
    if (route == 'mcp') {
      await _handleMcp(request, id);
      return true;
    }

    await _text(request.response, HttpStatus.notFound, 'Unknown agent route');
    return true;
  }

  Future<void> _handleBackhaul(HttpRequest request, String id) async {
    if (_closed) {
      await _text(
        request.response,
        HttpStatus.serviceUnavailable,
        'Relay shutting down',
      );
      return;
    }

    final origin = request.headers.value('origin');
    if (!originGate.allowed(origin)) {
      await _text(request.response, HttpStatus.forbidden, 'Origin not allowed');
      return;
    }

    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!throttle.allow(ip)) {
      await _text(
        request.response,
        HttpStatus.tooManyRequests,
        'Too many requests',
      );
      return;
    }

    final protocols = _parseSubprotocols(request.headers);
    if (!protocols.contains(protocol)) {
      await _text(
        request.response,
        HttpStatus.badRequest,
        'Missing $protocol subprotocol',
      );
      return;
    }
    final tabKey = protocols.firstWhere(
      (p) => p != protocol && _hex64.hasMatch(p),
      orElse: () => '',
    );
    if (tabKey.isEmpty) {
      await _text(request.response, HttpStatus.unauthorized, 'Invalid tab key');
      return;
    }
    final derivedBearer = _sha256Hex(tabKey);
    final derivedId = _sha256Hex(derivedBearer);
    if (!_constantTimeEquals(derivedId, id)) {
      await _text(request.response, HttpStatus.unauthorized, 'Invalid tab key');
      return;
    }

    final now = _clock();
    var pairing = _activePairing(id, now);
    final wantsStart = request.uri.queryParameters['start'] == '1';

    if (pairing == null && wantsStart && !_expiredIds.contains(id)) {
      if (_pairings.length >= maxPairings) {
        await _text(
          request.response,
          HttpStatus.serviceUnavailable,
          'Relay at capacity',
        );
        return;
      }
      final bucket = rateLimitBucketForIp(ip);
      final perIp = _pairings.values.where((p) => p.clientIp == bucket).length;
      if (perIp >= maxPairingsPerIp) {
        await _text(
          request.response,
          HttpStatus.tooManyRequests,
          'Too many active pairings for this IP',
        );
        return;
      }
      pairing = _AgentPairing(
        id: id,
        clientIp: bucket,
        expiresAt: now.add(
          leaseDuration < maxLifetime ? leaseDuration : maxLifetime,
        ),
        endsAt: now.add(maxLifetime),
      );
      _pairings[id] = pairing;
      _scheduleExpiry(pairing);
    }

    final WebSocket socket;
    try {
      socket = await upgradeBoundedWebSocket(
        request,
        maxMessageBytes: maxRequestBytes,
        protocol: protocol,
      );
    } catch (_) {
      return;
    }

    if (_closed ||
        pairing == null ||
        !identical(_activePairing(id, _clock()), pairing)) {
      socket.add(jsonEncode({'type': 'expired'}));
      await socket.close(4001, 'Pair again in the editor');
      return;
    }

    final previous = pairing.socket;
    if (previous != null) {
      pairing.failPending('Tab reconnected');
      unawaited(previous.close(4000, 'Tab reconnected'));
    }
    pairing.invalidateConnection();
    pairing.connectionId = _randomHex(16);
    pairing.registrations = 0;
    pairing.socket = socket;
    socket.pingInterval = const Duration(seconds: 20);

    _listenTab(pairing, socket);
  }

  void _listenTab(_AgentPairing pairing, WebSocket socket) {
    socket.listen(
      (raw) {
        if (!identical(pairing.socket, socket)) return;
        final bytes = switch (raw) {
          List<int> data => data,
          String text => utf8.encode(text),
          _ => null,
        };
        if (bytes == null || bytes.length > maxRequestBytes) return;
        final Object? decoded;
        try {
          decoded = jsonDecode(utf8.decode(bytes));
        } catch (_) {
          return;
        }
        if (decoded is! Map<String, dynamic>) return;
        final type = decoded['type'];
        if (type == 'register') {
          if (raw.length > _maxRegisterBytes) return;
          if (pairing.registrations >= 4) return;
          pairing.registrations++;
          _applyRegistration(pairing, socket, decoded);
        } else if (type == 'prove-player') {
          _provePlayer(pairing, socket, decoded['nonce']);
        } else if (type == 'reply') {
          _handleTabReply(pairing, decoded);
        }
      },
      onDone: () {
        if (!identical(pairing.socket, socket)) return;
        pairing.invalidateConnection();
        pairing.failPending('Editor tab disconnected');
        // Clean tab close (1000 / 1001) ends the pairing immediately.
        // Abnormal closes leave the pairing alive for reconnect until expiry.
        if (socket.closeCode == 1000 || socket.closeCode == 1001) {
          _expirePairing(pairing, notifySocket: false);
        }
      },
      onError: (_) {
        if (!identical(pairing.socket, socket)) return;
        pairing.invalidateConnection();
        pairing.failPending('Editor tab disconnected');
      },
      cancelOnError: true,
    );
  }

  void _applyRegistration(
    _AgentPairing pairing,
    WebSocket socket,
    Map<String, dynamic> frame,
  ) {
    final serverName = frame['serverName'];
    if (serverName is! String || serverName.trim().isEmpty) return;
    final version =
        frame['version'] is String && (frame['version'] as String).isNotEmpty
        ? (frame['version'] as String).substring(
            0,
            min((frame['version'] as String).length, 32),
          )
        : '1.0.0';
    final instructions = frame['instructions'] is String
        ? (frame['instructions'] as String).substring(
            0,
            min((frame['instructions'] as String).length, 4096),
          )
        : '';
    final rawTools = frame['tools'];
    if (rawTools is! List || rawTools.length > maxToolsPerTab) return;

    final parsedTools = <Map<String, dynamic>>[];
    final seenNames = <String>{};
    for (final entry in rawTools) {
      if (entry is! Map<String, dynamic>) return;
      final name = entry['name'];
      final description = entry['description'];
      final inputSchema = entry['inputSchema'];
      if (name is! String ||
          !_toolName.hasMatch(name) ||
          name == 'refresh_pairing' ||
          !seenNames.add(name)) {
        return;
      }
      if (description is! String || description.length > 2048) return;
      final schema = inputSchema is Map<String, dynamic>
          ? inputSchema
          : const <String, dynamic>{'type': 'object', 'properties': {}};
      parsedTools.add({
        'name': name,
        'description': description,
        'inputSchema': schema,
      });
    }

    pairing.serverName = serverName.trim().substring(
      0,
      min(serverName.trim().length, 64),
    );
    pairing.version = version;
    pairing.instructions = instructions;
    pairing.tools = parsedTools;
    pairing.toolNames = seenNames;
    if (identical(pairing.socket, socket) &&
        socket.readyState == WebSocket.open) {
      socket.add(jsonEncode({'type': 'registered'}));
    }
  }

  void _handleTabReply(_AgentPairing pairing, Map<String, dynamic> frame) {
    final callId = frame['id'];
    if (callId is! String) return;
    final pending = pairing.pending.remove(callId);
    if (pending == null) return;
    pending.timer.cancel();

    final ok = frame['ok'] == true;
    if (!ok) {
      final err = frame['error'] is String
          ? frame['error'] as String
          : 'Tool execution failed.';
      pending.completer.complete(_TabCallReply.error(err));
      return;
    }

    final rawContent = frame['content'];
    final content = <Map<String, dynamic>>[];
    if (rawContent is List) {
      for (final item in rawContent) {
        if (item is! Map<String, dynamic>) continue;
        final type = item['type'];
        if (type == 'text' && item['text'] is String) {
          content.add({'type': 'text', 'text': item['text']});
        } else if (type == 'image' &&
            item['data'] is String &&
            item['mimeType'] is String) {
          content.add({
            'type': 'image',
            'data': item['data'],
            'mimeType': item['mimeType'],
          });
        }
      }
    } else if (frame.containsKey('result')) {
      content.add({'type': 'text', 'text': jsonEncode(frame['result'])});
    }

    if (content.isEmpty) {
      content.add({'type': 'text', 'text': '{}'});
    }
    pending.completer.complete(_TabCallReply.ok(content));
  }

  Future<void> _handleMcp(HttpRequest request, String id) async {
    if (_closed) {
      await _text(
        request.response,
        HttpStatus.serviceUnavailable,
        'Relay shutting down',
      );
      return;
    }

    final ip = resolveClientIp(request, trustedProxies: trustedProxies);
    if (!mcpThrottle.allow(ip)) {
      await _text(
        request.response,
        HttpStatus.tooManyRequests,
        'Too many MCP requests',
      );
      return;
    }

    if (request.method != 'POST') {
      request.response.headers.set('allow', 'POST');
      await _text(
        request.response,
        HttpStatus.methodNotAllowed,
        'Use POST for MCP requests',
      );
      return;
    }

    final auth = request.headers.value(HttpHeaders.authorizationHeader) ?? '';
    if (!auth.startsWith('Bearer ')) {
      await _text(
        request.response,
        HttpStatus.unauthorized,
        'Missing Bearer token',
      );
      return;
    }
    final bearer = auth.substring('Bearer '.length).trim();
    if (!_hex64.hasMatch(bearer) ||
        !_constantTimeEquals(_sha256Hex(bearer), id)) {
      await _text(
        request.response,
        HttpStatus.unauthorized,
        'Invalid Bearer token',
      );
      return;
    }

    final now = _clock();
    final pairing = _activePairing(id, now);
    if (pairing == null ||
        pairing.socket == null ||
        pairing.socket!.readyState != WebSocket.open) {
      await _text(
        request.response,
        HttpStatus.gone,
        'Pairing expired or editor tab closed. Pair again in the editor.',
      );
      return;
    }

    if (pairing.pending.length >= maxPendingCalls) {
      await _text(request.response, HttpStatus.tooManyRequests, 'Tab is busy');
      return;
    }

    final bodyText = await _readBoundedUtf8(request, maxRequestBytes);
    if (bodyText == null) {
      await _text(
        request.response,
        HttpStatus.requestEntityTooLarge,
        'MCP request exceeds ${maxRequestBytes ~/ (1024 * 1024)} MiB limit',
      );
      return;
    }

    final Object? decoded;
    try {
      decoded = jsonDecode(bodyText);
    } catch (_) {
      await _jsonRpcError(
        request.response,
        HttpStatus.badRequest,
        null,
        -32700,
        'Invalid JSON',
      );
      return;
    }
    if (decoded is! Map<String, dynamic> || decoded['method'] is! String) {
      await _jsonRpcError(
        request.response,
        HttpStatus.badRequest,
        decoded is Map ? decoded['id'] : null,
        -32600,
        'Invalid JSON-RPC request',
      );
      return;
    }

    final rpcId = decoded['id'];
    final method = decoded['method'] as String;
    final params = decoded['params'] is Map<String, dynamic>
        ? decoded['params'] as Map<String, dynamic>
        : const <String, dynamic>{};

    // Notifications (no id) get 202 Accepted.
    if (rpcId == null) {
      request.response.statusCode = HttpStatus.accepted;
      await request.response.close();
      return;
    }

    switch (method) {
      case 'initialize':
        final requestedVersion = params['protocolVersion'] is String
            ? params['protocolVersion'] as String
            : defaultMcpProtocolVersion;
        final clientInfo = params['clientInfo'];
        final agentName = clientInfo is Map && clientInfo['name'] is String
            ? (clientInfo['name'] as String)
            : 'Agent';
        final trimmedAgent = agentName.substring(0, min(agentName.length, 80));
        if (pairing.socket?.readyState == WebSocket.open) {
          pairing.socket!.add(
            jsonEncode({'type': 'agent', 'name': trimmedAgent}),
          );
        }
        final combinedInstructions = pairing.instructions.isEmpty
            ? _renewalInstructions
            : '${pairing.instructions}\n\n$_renewalInstructions';
        await _jsonRpcResult(request.response, rpcId, {
          'protocolVersion': requestedVersion,
          'capabilities': {'tools': <String, Object?>{}},
          'serverInfo': {
            'name': pairing.serverName,
            'version': pairing.version,
          },
          'instructions': combinedInstructions,
        });
        return;

      case 'ping':
        await _jsonRpcResult(
          request.response,
          rpcId,
          const <String, Object?>{},
        );
        return;

      case 'tools/list':
        await _jsonRpcResult(request.response, rpcId, {
          'tools': [_refreshPairingToolSpec, ...pairing.tools],
        });
        return;

      case 'tools/call':
        final toolName = params['name'];
        if (toolName is! String) {
          await _jsonRpcError(
            request.response,
            HttpStatus.ok,
            rpcId,
            -32602,
            'Missing tool name',
          );
          return;
        }
        final args = params['arguments'] is Map<String, dynamic>
            ? params['arguments'] as Map<String, dynamic>
            : const <String, dynamic>{};

        if (toolName == 'refresh_pairing') {
          final currentNow = _clock();
          if (!currentNow.isBefore(pairing.expiresAt) ||
              pairing.socket?.readyState != WebSocket.open) {
            await _text(
              request.response,
              HttpStatus.gone,
              'Pairing expired. Pair again in the editor.',
            );
            return;
          }
          final candidate = currentNow.add(leaseDuration);
          pairing.expiresAt = candidate.isBefore(pairing.endsAt)
              ? candidate
              : pairing.endsAt;
          _scheduleExpiry(pairing);
          final schedule = _pairingSchedule(pairing);
          await _jsonRpcResult(request.response, rpcId, {
            'isError': false,
            'content': [
              {'type': 'text', 'text': jsonEncode(schedule)},
            ],
          });
          return;
        }

        if (!pairing.toolNames.contains(toolName)) {
          await _jsonRpcError(
            request.response,
            HttpStatus.ok,
            rpcId,
            -32602,
            'Unknown tool: $toolName',
          );
          return;
        }

        final reply = await _callTab(pairing, toolName, args);
        if (!reply.ok) {
          await _jsonRpcResult(request.response, rpcId, {
            'isError': true,
            'content': [
              {'type': 'text', 'text': reply.error ?? 'Tool call failed.'},
            ],
          });
          return;
        }
        await _jsonRpcResult(request.response, rpcId, {
          'isError': false,
          'content': reply.content,
        });
        return;

      default:
        await _jsonRpcError(
          request.response,
          HttpStatus.ok,
          rpcId,
          -32601,
          'Method not found: $method',
        );
    }
  }

  Future<_TabCallReply> _callTab(
    _AgentPairing pairing,
    String tool,
    Map<String, dynamic> args,
  ) {
    final socket = pairing.socket;
    if (socket == null || socket.readyState != WebSocket.open) {
      return Future.value(_TabCallReply.error('Editor tab disconnected.'));
    }
    if (pairing.pending.length >= maxPendingCalls) {
      return Future.value(_TabCallReply.error('Tab is busy.'));
    }

    final callId = _randomHex(16);
    final completer = Completer<_TabCallReply>();
    final timer = Timer(callTimeout, () {
      final removed = pairing.pending.remove(callId);
      if (removed != null && !removed.completer.isCompleted) {
        removed.completer.complete(
          _TabCallReply.error('The editor timed out. Retry the same request.'),
        );
      }
    });
    pairing.pending[callId] = _PendingCall(completer, timer);

    try {
      socket.add(
        jsonEncode({'type': 'call', 'id': callId, 'tool': tool, 'args': args}),
      );
    } catch (_) {
      pairing.pending.remove(callId);
      timer.cancel();
      return Future.value(_TabCallReply.error('Editor tab disconnected.'));
    }
    return completer.future;
  }

  _AgentPairing? _activePairing(String id, DateTime now) {
    final pairing = _pairings[id];
    if (pairing == null) return null;
    if (!now.isBefore(pairing.expiresAt)) {
      _expirePairing(pairing, notifySocket: true);
      return null;
    }
    return pairing;
  }

  void _scheduleExpiry(_AgentPairing pairing) {
    pairing.expiryTimer?.cancel();
    final delay = pairing.expiresAt.difference(_clock());
    pairing.expiryTimer = Timer(
      delay.isNegative ? Duration.zero : delay,
      () => _expirePairing(pairing, notifySocket: true),
    );
  }

  void _expirePairing(_AgentPairing pairing, {required bool notifySocket}) {
    pairing.expiryTimer?.cancel();
    pairing.expiryTimer = null;
    _pairings.remove(pairing.id);
    _expiredIds.add(pairing.id);
    if (_expiredIds.length > 4096) {
      _expiredIds.remove(_expiredIds.first);
    }
    pairing.failPending('Pairing expired');
    final socket = pairing.socket;
    pairing.invalidateConnection();
    if (notifySocket && socket != null && socket.readyState == WebSocket.open) {
      try {
        socket.add(jsonEncode({'type': 'expired'}));
      } catch (_) {}
      unawaited(socket.close(4001, 'Pairing expired'));
    }
  }

  Map<String, Object?> _pairingSchedule(_AgentPairing pairing) {
    final refreshLead = const Duration(minutes: 5);
    final hasMoreWindow = pairing.expiresAt.isBefore(pairing.endsAt);
    final refreshAt = hasMoreWindow
        ? pairing.expiresAt.subtract(refreshLead).toUtc().toIso8601String()
        : null;
    return {
      'expiresAt': pairing.expiresAt.toUtc().toIso8601String(),
      'refreshAt': refreshAt,
      'pairAgainBy': pairing.endsAt.toUtc().toIso8601String(),
    };
  }

  Future<void> close() async {
    _closed = true;
    final active = _pairings.values.toList();
    _pairings.clear();
    for (final pairing in active) {
      pairing.expiryTimer?.cancel();
      pairing.failPending('Relay shutting down');
      final socket = pairing.socket;
      pairing.invalidateConnection();
      if (socket != null) {
        await socket.close(1001, 'Relay shutting down').catchError((_) {});
      }
    }
  }

  static List<String> _parseSubprotocols(HttpHeaders headers) {
    final values = headers['sec-websocket-protocol'];
    if (values == null) return const [];
    return [
      for (final header in values)
        for (final part in header.split(','))
          if (part.trim().isNotEmpty) part.trim(),
    ];
  }

  static Future<String?> _readBoundedUtf8(
    HttpRequest request,
    int limit,
  ) async {
    if (request.contentLength > limit) return null;
    final bytes = <int>[];
    try {
      await for (final chunk in request.timeout(const Duration(seconds: 15))) {
        if (bytes.length + chunk.length > limit) return null;
        bytes.addAll(chunk);
      }
    } on TimeoutException {
      return null;
    }
    return utf8.decode(bytes, allowMalformed: false);
  }

  static String _sha256Hex(String value) =>
      crypto.sha256.convert(utf8.encode(value)).toString();

  static String _randomHex(int byteLength) => List.generate(
    byteLength,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  static Future<void> _text(
    HttpResponse response,
    int status,
    String message,
  ) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.text;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.write(message);
    await response.close();
  }

  static Future<void> _jsonRpcResult(
    HttpResponse response,
    Object? id,
    Map<String, Object?> result,
  ) async {
    response.statusCode = HttpStatus.ok;
    response.headers.contentType = ContentType.json;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.add(
      utf8.encode(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result})),
    );
    await response.close();
  }

  static Future<void> _jsonRpcError(
    HttpResponse response,
    int httpStatus,
    Object? id,
    int code,
    String message,
  ) async {
    response.statusCode = httpStatus;
    response.headers.contentType = ContentType.json;
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.add(
      utf8.encode(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'error': {'code': code, 'message': message},
        }),
      ),
    );
    await response.close();
  }

  static const _refreshPairingToolSpec = <String, Object?>{
    'name': 'refresh_pairing',
    'description':
        'Extend this active pairing for up to 30 minutes from now, within '
        'four hours of pairing. Keep the same bearer. Returns UTC expiry, '
        'next refresh time and hard deadline.',
    'inputSchema': {'type': 'object', 'properties': <String, Object?>{}},
  };
}

class _AgentPairing {
  _AgentPairing({
    required this.id,
    required this.clientIp,
    required this.expiresAt,
    required this.endsAt,
  });

  final String id;
  final String clientIp;
  DateTime expiresAt;
  final DateTime endsAt;

  WebSocket? socket;
  String connectionId = '';
  VerifiedAgentPairing? verified;
  final challenges = <String, PairingChallenge>{};

  void clearChallenges() {
    for (final challenge in challenges.values) {
      challenge._finish(null);
    }
    challenges.clear();
  }

  void invalidateConnection() {
    socket = null;
    clearChallenges();
    verified?._revoke();
    verified = null;
  }

  Timer? expiryTimer;
  int registrations = 0;
  String serverName = 'devolve-game';
  String version = '1.0.0';
  String instructions = '';
  List<Map<String, dynamic>> tools = const [];
  Set<String> toolNames = const {};
  final Map<String, _PendingCall> pending = {};

  void failPending(String message) {
    final entries = pending.values.toList();
    pending.clear();
    for (final entry in entries) {
      entry.timer.cancel();
      if (!entry.completer.isCompleted) {
        entry.completer.complete(_TabCallReply.error(message));
      }
    }
  }
}

class _PendingCall {
  _PendingCall(this.completer, this.timer);

  final Completer<_TabCallReply> completer;
  final Timer timer;
}

class _TabCallReply {
  _TabCallReply.ok(this.content) : ok = true, error = null;
  _TabCallReply.error(this.error) : ok = false, content = const [];

  final bool ok;
  final List<Map<String, dynamic>> content;
  final String? error;
}
