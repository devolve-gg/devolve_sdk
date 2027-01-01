import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:devolve_publishing/devolve_publishing.dart';

import 'command.dart';

final class WhoamiCommand extends CliCommand {
  WhoamiCommand(CliRuntime runtime)
    : super(
        runtime,
        'whoami',
        'Show the active host, publisher DID and personal data server.',
      );

  @override
  Future<Json> execute() => withPublisher((session, repo) async {
    final who = <String, dynamic>{'did': repo.did, 'pds': repo.pds.toString()};
    try {
      final profile = await HttpIdentityResolver(
        httpClient: client,
      ).resolve(repo.did).timeout(const Duration(seconds: 8));
      if (profile.handle != 'handle.invalid') who['handle'] = profile.handle;
    } on Exception {
      // The verified DID and PDS are sufficient if handle lookup is offline.
    }
    return who;
  });
}
