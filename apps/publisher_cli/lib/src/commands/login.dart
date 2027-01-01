import 'package:devolve_publishing/devolve_publishing.dart';

import '../context.dart';
import 'command.dart';

final class LoginCommand extends CliCommand {
  LoginCommand(CliRuntime runtime)
    : super(
        runtime,
        'login',
        'Sign in with an AT Protocol handle using browser approval.',
        argument: 'handle',
        optional: true,
      ) {
    addManualAuthorization();
    argParser.addFlag('hosted', negatable: false, hide: true);
  }

  @override
  Future<Json> execute() async {
    io.requireInteraction(
      'Login requires browser approval. Run devolve login interactively first.',
    );
    final hosted = options.flag('hosted');
    if (hosted) {
      final pds = pdsLabel((await context).suggestedPds);
      io.err.writeln(
        'login --hosted is deprecated. Select storage with devolve preview <folder> --upload-bundle-to $pds.',
      );
    }
    return withSession(
      (session) => session.signIn(
        options.rest.firstOrNull,
        reuse: hosted,
        askHandle: () => io.prompt('AT Protocol handle: '),
      ),
    );
  }
}
