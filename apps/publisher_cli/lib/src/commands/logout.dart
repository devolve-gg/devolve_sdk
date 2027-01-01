import 'package:devolve_publishing/devolve_publishing.dart';

import 'command.dart';

final class LogoutCommand extends CliCommand {
  LogoutCommand(CliRuntime runtime)
    : super(
        runtime,
        'logout',
        'Revoke publisher and build grants and clear this installation’s saved sessions.',
      );

  @override
  Future<Json> execute() => withSession((session) => session.signOut());
}
