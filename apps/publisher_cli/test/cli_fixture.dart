import 'dart:convert';
import 'dart:io';

import 'package:devolve_publisher_cli/devolve_publisher_cli.dart' as cli;
import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:test/test.dart';

Future<Json> invoke(List<String> args, {int exit = 0}) async {
  final output = StringBuffer();
  final diagnostics = StringBuffer();
  final result = await cli.run(args, output: output, diagnostics: diagnostics);
  expect(result, exit, reason: '$args → $output $diagnostics');
  expect(diagnostics.toString(), isEmpty, reason: '$args');
  return object(jsonDecode(output.toString()));
}

Future<File> writeTestKey(Directory directory, {int byte = 7}) async {
  final key = File.fromUri(directory.uri.resolve('test.key'));
  await key.writeAsBytes(List.filled(32, byte));
  if (!Platform.isWindows) {
    final result = await Process.run('chmod', ['600', key.path]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  }
  return key;
}
