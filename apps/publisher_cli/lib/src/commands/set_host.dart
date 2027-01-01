import 'package:devolve_publishing/devolve_publishing.dart';

import '../context.dart';
import 'command.dart';

final class SetHostCommand extends CliCommand {
  SetHostCommand(CliRuntime runtime)
    : super(
        runtime,
        'set-host',
        'Discover and select a Devolve installation by its API origin.',
        argument: 'https-origin',
      );

  @override
  Future<Json> execute() async =>
      (await Context.setHost(options.rest.single, config, client)).label;
}
