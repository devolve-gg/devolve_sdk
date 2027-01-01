import 'package:devolve_publishing/devolve_publishing.dart';

import '../version.dart';
import 'command.dart';

final class VersionCommand extends CliCommand {
  VersionCommand(CliRuntime runtime)
    : super(
        runtime,
        'version',
        'Show CLI version, source revision, platform and Dart version.',
      );

  @override
  Future<Json> execute() async => versionInfo;
}
