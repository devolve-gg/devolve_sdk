import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:devolve_publishing/wasm_abi.dart' show wasmMaxModuleBytes;
import 'package:devolve_multiplayer_runtime/src/common.dart';
import 'package:devolve_multiplayer_runtime/src/wasm_host.dart';

Future<void> main(List<String> args) async {
  try {
    await _run(args);
  } catch (error) {
    final message = switch (error) {
      FormatException() => error.message,
      FileSystemException() => error.message,
      WasmFailure() => error.message,
      Refused() => error.message,
      _ => null,
    };
    if (message == null) rethrow;
    stderr.writeln(message);
    exitCode = 1;
  }
}

Future<void> _run(List<String> args) async {
  final parser = ArgParser();
  parser.addCommand('validate')..addFlag('deterministic', negatable: false);
  parser.addCommand('preview')
    ..addFlag('deterministic', negatable: false)
    ..addOption('input', defaultsTo: '{}')
    ..addOption('actor')
    ..addOption(
      'now-ms',
      help: 'Override the preview Unix epoch milliseconds.',
    );
  final options = parser.parse(args).command;
  switch (options?.name) {
    case 'validate' || 'preview':
      final preview = options!.name == 'preview';
      if (options.rest.length != (preview ? 2 : 1)) {
        throw const FormatException(
          'Specify the Wasm module and an operation for preview',
        );
      }
      final deterministic = options.flag('deterministic');
      final file = File(options.rest.first);
      if (await file.length() > wasmMaxModuleBytes) {
        throw const FormatException('Module exceeds 512 KiB');
      }
      final module = await file.readAsBytes();
      final host = WasmHost(
        Platform.environment['WORKER_WASM_HOST'] ?? 'devolve-wasm-host',
      );
      try {
        await host.validate(module, deterministic ? 'deterministic' : 'standard');
        if (preview) {
          final rawNowMs = options.option('now-ms');
          final nowMs = rawNowMs == null ? null : int.tryParse(rawNowMs);
          if (rawNowMs != null && (nowMs == null || nowMs < 0)) {
            throw const FormatException(
              '--now-ms must be a non-negative integer',
            );
          }
          final result = await host.run(
            module,
            {
              'operation': options.rest[1],
              'actor': options.option('actor'),
              'input': jsonDecode(options.option('input')!),
            },
            deterministic: deterministic,
            nowMs: nowMs,
          );
          stdout.writeln(jsonEncode(result.result));
        } else {
          stdout.writeln('Valid worker ABI.');
        }
      } finally {
        await host.close();
      }
    default:
      throw FormatException(
        'Usage: worker-tool ${parser.commands.keys.join(' | ')}',
      );
  }
}
