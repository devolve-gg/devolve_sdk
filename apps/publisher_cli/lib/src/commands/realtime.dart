import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;

import '../failure.dart';
import '../publisher_session.dart';
import 'command.dart';

const _realtimeConsentMessage =
    'Authorize Managed Realtime access in an interactive run first.';
const _realtimeInvalidMessage = 'Invalid Managed Realtime authorization.';
const _realtimeWrongAccountMessage =
    'Approve Managed Realtime with the account signed in to the CLI.';
const _realtimeIncompleteMessage =
    'Managed Realtime authorization did not complete. Run the command again to approve access.';

({String? did, String rkey}) _parseGameArg(
  String rawInput,
  Never Function(String) fail,
) {
  final trimmed = rawInput.trim();
  if (isGameKey(trimmed)) {
    return (did: null, rkey: trimmed);
  }
  if (trimmed.startsWith('at://')) {
    final rest = trimmed.substring('at://'.length);
    final parts = rest.split('/');
    if (parts.length == 3 &&
        validDid(parts[0]) &&
        parts[1] == catalogCollection &&
        isGameKey(parts[2])) {
      return (did: parts[0], rkey: parts[2]);
    }
  }
  fail(
    'Supply your game’s 13-character ID, reverse-domain ID, or full gg.devolve.game.catalog AT URI.',
  );
}

String? _extractApiErrorMessage(Json? payload) {
  final err = payload?['error'];
  if (err is Map && err['message'] is String) {
    return err['message'] as String;
  }
  if (err is String && err.isNotEmpty) return err;
  return null;
}

Future<Json> _requestRealtimeJson(
  http.Client client,
  Uri uri, {
  required String sessionToken,
  String method = 'GET',
  Map<String, Object?>? body,
}) async {
  final reply = await response(
    client,
    request(
      method,
      uri,
      headers: {'authorization': 'Bearer $sessionToken'},
      body: body,
    ),
    max: 64 * 1024,
  );
  final payload = decode(reply);
  if (reply.statusCode >= 200 && reply.statusCode < 300 && payload != null) {
    return payload;
  }
  if (reply.statusCode == 401) {
    throw const PublishingException(
      'Managed Realtime authorization expired.',
      status: 401,
    );
  }
  final apiMessage = _extractApiErrorMessage(payload);
  switch (reply.statusCode) {
    case 429:
      throw CliFailure(
        'quota_exceeded',
        apiMessage ??
            'Free tier Managed Realtime limit reached. Disable another game first with devolve realtime disable <game>.',
      );
    case 403:
      throw CliFailure(
        'forbidden',
        apiMessage ?? 'Managed Realtime is not permitted for this game.',
      );
    case 400:
      throw CliFailure(
        'invalid_input',
        apiMessage ?? 'Invalid Managed Realtime request.',
      );
    default:
      throw PublishingException(
        apiMessage ?? 'Request failed (HTTP ${reply.statusCode}) at ${uri.path}.',
        status: reply.statusCode,
      );
  }
}

Json _formatGrant(Json grant) {
  final gameUri = grant['gameUri'] as String;
  final rkey = gameUri.split('/').last;
  final updatedAt = grant['updatedAt'];
  final String? isoUpdated = switch (updatedAt) {
    int seconds =>
      DateTime.fromMillisecondsSinceEpoch(
        seconds * 1000,
        isUtc: true,
      ).toIso8601String(),
    String text when text.isNotEmpty => text,
    _ => null,
  };
  return {
    'gameRkey': rkey,
    'gameUri': gameUri,
    'enabled': grant['enabled'] == true,
    'tier': grant['tier'] ?? 'free',
    'updatedAt': ?isoUpdated,
  };
}

Future<T> _withRealtimeSession<T>(
  PublisherSession session,
  String owner,
  Future<T> Function(String token) action,
) => session.builds.withAppViewSession(
  owner,
  action,
  consentMessage: _realtimeConsentMessage,
  invalidMessage: _realtimeInvalidMessage,
  wrongAccountMessage: _realtimeWrongAccountMessage,
  incompleteMessage: _realtimeIncompleteMessage,
);

/// Enables or disables Managed Realtime hosting for one of the publisher's games.
final class RealtimeToggleCommand extends CliCommand {
  RealtimeToggleCommand(
    CliRuntime runtime,
    String action,
    String description, {
    required this.enabled,
  }) : super(runtime, action, description, argument: 'game') {
    addManualAuthorization();
  }

  final bool enabled;

  @override
  Future<Json> execute() async {
    final parsed = _parseGameArg(options.rest.single, usageException);
    if (options.flag('no-browser')) {
      io.requireInteraction('--no-browser requires an interactive run.');
    }
    return withSession((session) async {
      final owner = await session.savedOwner();
      if (parsed.did != null && parsed.did != owner) {
        throw const CliFailure(
          'forbidden',
          'You can only manage Managed Realtime for games under the signed-in publisher account.',
        );
      }
      final gameUri = 'at://$owner/$catalogCollection/${parsed.rkey}';
      final reply = await _withRealtimeSession(
        session,
        owner,
        (token) => _requestRealtimeJson(
          client,
          session.context.appview.resolve('/v1/publisher/realtime'),
          sessionToken: token,
          method: 'POST',
          body: {'gameUri': gameUri, 'enabled': enabled},
        ),
      );
      if (reply['grant'] is! Json) {
        throw const PublishingException('Unexpected Managed Realtime response.');
      }
      return {'did': owner, ..._formatGrant(object(reply['grant']))};
    });
  }
}

/// Lists Managed Realtime grants and free-tier quota for the signed-in publisher.
final class RealtimeListCommand extends CliCommand {
  RealtimeListCommand(CliRuntime runtime)
    : super(
        runtime,
        'list',
        'List Managed Realtime grants for the signed-in publisher.',
      ) {
    addManualAuthorization();
  }

  @override
  Future<Json> execute() async {
    if (options.flag('no-browser')) {
      io.requireInteraction('--no-browser requires an interactive run.');
    }
    return withSession((session) async {
      final owner = await session.savedOwner();
      final reply = await _withRealtimeSession(
        session,
        owner,
        (token) => _requestRealtimeJson(
          client,
          session.context.appview.resolve('/v1/publisher/realtime'),
          sessionToken: token,
        ),
      );
      final rawGrants = (reply['grants'] as List? ?? const []).cast<Json>();
      final grants = [for (final grant in rawGrants) _formatGrant(grant)];
      final enabledCount = grants.where((g) => g['enabled'] == true).length;
      return {
        'did': owner,
        'maxFreeGames': reply['maxFreeGames'] ?? 3,
        'enabledCount': enabledCount,
        'grants': grants,
      };
    });
  }
}
