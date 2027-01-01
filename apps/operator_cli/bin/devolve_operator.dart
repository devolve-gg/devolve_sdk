import 'dart:io';

import 'package:devolve_operator_cli/devolve_operator_cli.dart';

Future<void> main(List<String> arguments) async {
  exitCode = await run(arguments);
}
