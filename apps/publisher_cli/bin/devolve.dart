import 'dart:io';

import 'package:devolve_publisher_cli/devolve_publisher_cli.dart';

Future<void> main(List<String> arguments) async {
  exitCode = await run(arguments);
}
