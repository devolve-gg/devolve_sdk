import 'package:devolve_publishing/devolve_publishing.dart';

import '../build_folder.dart';
import 'command.dart';

final class CheckCommand extends CliCommand {
  CheckCommand(CliRuntime runtime)
    : super(
        runtime,
        'check',
        'Check a browser build locally without signing in or uploading files.',
        argument: 'folder',
      );

  @override
  Future<Json> execute() async {
    final build = (await readBuild(options.rest.single)).build;
    return buildReport(build);
  }
}
