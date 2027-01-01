import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:devolve_publishing/devolve_publishing.dart';

import 'failure.dart';

/// Keep machine-readable output on stdout and terminal interaction on stderr.
final class CliIO {
  CliIO({StringSink? output, StringSink? diagnostics})
    : out = output ?? stdout,
      err = diagnostics ?? stderr;

  final StringSink out, err;
  bool json = false;
  bool nonInteractive = false;

  bool get canPrompt => !nonInteractive && !json && stdin.hasTerminal;

  void requireInteraction(String reason) {
    if (nonInteractive) throw CliFailure.interaction(reason);
  }

  String? prompt(String text) {
    if (!canPrompt)
      throw const CliFailure.interaction(
        'Run this command in an interactive terminal.',
      );
    err.write(text);
    return stdin.readLineSync()?.trim();
  }

  void help(String usage) =>
      out.writeln(json ? jsonEncode({'help': usage}) : usage);

  void result(Json result) {
    if (json) {
      out.writeln(jsonEncode(result));
      return;
    }
    if (result['games'] case final List games) {
      _printGamesTable(games, result['nextCursor']);
      return;
    }
    final width = result.keys.isEmpty
        ? 14
        : result.keys
              .map((key) => key.length)
              .fold<int>(12, (a, b) => a > b ? a : b);
    for (final item in result.entries) {
      final value = item.value;
      final formatted = value is Map || value is List
          ? const JsonEncoder.withIndent('  ').convert(value)
          : value;
      out.writeln('${item.key.padRight(width)}  $formatted');
    }
  }

  void _printGamesTable(List games, Object? nextCursor) {
    if (games.isEmpty) {
      out.writeln('No published games.');
      return;
    }
    final rows = [
      ('GAME RKEY', 'NAME', 'VERSION', 'PLAY URL'),
      for (final item in games.cast<Map>())
        (
          '${item['gameRkey'] ?? item['game'] ?? ''}',
          '${item['name'] ?? ''}',
          '${item['version'] ?? '-'}',
          '${item['playUrl'] ?? ''}',
        ),
    ];
    final w1 = rows.map((r) => r.$1.length).reduce((a, b) => a > b ? a : b);
    final w2 = rows.map((r) => r.$2.length).reduce((a, b) => a > b ? a : b);
    final w3 = rows.map((r) => r.$3.length).reduce((a, b) => a > b ? a : b);
    for (final r in rows) {
      out.writeln(
        '${r.$1.padRight(w1)}  ${r.$2.padRight(w2)}  ${r.$3.padRight(w3)}  ${r.$4}',
      );
    }
    if (nextCursor is String && nextCursor.isNotEmpty) {
      out.writeln('\nNext cursor: $nextCursor');
    }
  }

  void report(Object error) {
    final failure = CliFailure.from(error);
    if (json) {
      out.writeln(
        jsonEncode({
          'code': failure.code,
          'error': failure.message,
          'detail': ?failure.detail,
        }),
      );
    } else {
      err.writeln(failure.message);
      if (error is UsageException) err.writeln(error.usage);
      if (failure.detail?['preview'] case final String preview)
        err.writeln(preview);
    }
  }

  Future<void> authorize(Uri url, {required bool manual}) async {
    requireInteraction('Sign in interactively before using this command.');
    if (!manual && url.isScheme('https') && await open(url)) {
      err.writeln(
        'Finish authorization in your browser. If it did not open, retry with --no-browser.',
      );
      return;
    }
    err.writeln('Open this authorization URL in a browser on this machine.');
    err.writeln(url);
  }

  Future<bool> open(Uri url) async {
    requireInteraction('Opening a browser requires an interactive run.');
    try {
      await Process.start(
        Platform.isWindows
            ? 'rundll32'
            : Platform.isMacOS
            ? 'open'
            : 'xdg-open',
        [if (Platform.isWindows) 'url.dll,FileProtocolHandler', url.toString()],
        mode: ProcessStartMode.detached,
      );
      return true;
    } on ProcessException {
      return false;
    }
  }
}
