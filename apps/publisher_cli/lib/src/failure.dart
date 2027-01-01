import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:http/http.dart' as http;
import 'package:sqlite3/sqlite3.dart';

/// The public error code stays stable when a diagnostic is reworded.
final class CliFailure extends PublishingException {
  const CliFailure(this.code, super.message, {super.detail});
  const CliFailure.interaction(String message)
    : this('interaction_required', message);

  final String code;

  static CliFailure from(Object error) {
    final detail = error is PublishingException ? error.detail : null;
    switch (error) {
      case CliFailure():
        return error;
      case UsageException():
        return CliFailure('usage', error.message);
      case OAuthSessionRevokedException():
      case HubAuthRequired():
        return const CliFailure(
          'auth_required',
          'Repository authorization expired. Run devolve login.',
        );
      case OAuthException():
        return const CliFailure(
          'auth_failed',
          'AT Protocol authorization failed. Check the handle and try again.',
        );
      case FormatException():
        return CliFailure('invalid_input', error.message);
      case BlobLimitException():
        return CliFailure('blob_limit', error.message, detail: detail);
      case HubConflict():
      case PublishingConflict():
        return CliFailure('conflict', message(error), detail: detail);
      case PublishingException():
      case HubException():
        final status = error is PublishingException
            ? error.status
            : (error as HubException).status;
        final code = switch (status) {
          401 => 'auth_required',
          403 => 'forbidden',
          409 => 'conflict',
          _ => 'publish_failed',
        };
        return CliFailure(code, message(error), detail: detail);
      case TimeoutException():
        return const CliFailure(
          'timeout',
          'The operation timed out. Check the connection or authorization and try again.',
        );
      case http.ClientException():
      case SocketException():
      case TlsException():
        final reason = _networkReason(error);
        return CliFailure(
          'network',
          reason == null
              ? 'Could not reach the service. Check the connection and selected host.'
              : 'Could not reach the service ($reason). Check the connection and selected host.',
        );
      case FileSystemException():
        final target = error.path ?? 'a local file';
        final osMessage = error.osError?.message.trim();
        final reason = osMessage == null || osMessage.isEmpty
            ? ''
            : ' ($osMessage)';
        return CliFailure(
          'storage',
          'Could not access $target$reason. Check the path and permissions.',
        );
      case SqliteException():
        return const CliFailure(
          'storage',
          'Could not access the local CLI database.',
        );
      case StateError():
        return CliFailure('state', error.message);
      default:
        // Arbitrary exception strings can contain OAuth URLs or response data.
        return const CliFailure(
          'internal',
          'An unexpected CLI error occurred.',
        );
    }
  }

  static String? _networkReason(Object error) {
    String raw;
    if (error is SocketException) {
      raw = [error.message, error.osError?.message]
          .whereType<String>()
          .where((s) => s.trim().isNotEmpty)
          .toSet()
          .join(': ');
    } else if (error is TlsException) {
      raw = error.message;
    } else if (error is http.ClientException) {
      raw = error.message;
    } else {
      return null;
    }
    raw = raw.replaceAll(RegExp(r',?\s*uri=\S+'), '').trim();
    if (raw.isEmpty) return null;
    return raw.length > 160 ? '${raw.substring(0, 157)}...' : raw;
  }
}
