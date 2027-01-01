import 'dart:async';
import 'dart:io';

import 'package:devolve_publishing/devolve_publishing.dart';

import '../local_preview.dart';
import 'command.dart';

final class ServeCommand extends CliCommand {
  ServeCommand(CliRuntime runtime)
    : super(
        runtime,
        'serve',
        'Serve a browser build on this machine without signing in or uploading.\n'
            'Defaults to the current folder. Refresh the page to load edits.',
        argument: 'folder',
        optional: true,
      ) {
    argParser
      ..addOption(
        'port',
        valueHelp: 'PORT',
        defaultsTo: '0',
        help: 'Local port, or 0 to choose a free port.',
      )
      ..addFlag(
        'open',
        negatable: false,
        help: 'Open the preview in your default browser.',
      );
  }

  @override
  Future<Json?> execute() async {
    final port = int.tryParse(options.option('port')!, radix: 10);
    if (port == null || port < 0 || port > 65535) {
      usageException('Choose a port between 0 and 65535.');
    }
    final open = options.flag('open');
    if (open)
      io.requireInteraction('Omit --open to serve without opening a browser.');
    final preview = await LocalPreview.start(
      options.rest.firstOrNull ?? '.',
      port: port,
    );
    final stopped = Completer<void>();
    final signals = <StreamSubscription<ProcessSignal>>[];
    try {
      for (final signal in [
        ProcessSignal.sigint,
        if (!Platform.isWindows) ProcessSignal.sigterm,
      ]) {
        signals.add(
          signal.watch().listen((_) {
            if (!stopped.isCompleted) stopped.complete();
          }),
        );
      }
      io.result({
        'ok': true,
        'url': preview.url.toString(),
        'entry': preview.entry,
        'local': true,
        if (preview.services.isNotEmpty) 'services': preview.services,
      });
      if (!io.json) {
        io.err.writeln('Refresh to reload the build. Press Ctrl+C to stop.');
        if (preview.services.isNotEmpty) {
          io.err.writeln(
            'Hosted services are unavailable locally. Use devolve preview to test them.',
          );
        }
      }
      if (open && !await io.open(preview.url)) {
        io.err.writeln('Open the local URL in your browser.');
      }
      await stopped.future;
    } finally {
      for (final signal in signals) {
        await signal.cancel();
      }
      await preview.close();
    }
    return null;
  }
}
