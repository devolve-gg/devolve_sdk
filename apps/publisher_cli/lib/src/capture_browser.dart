import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:path/path.dart' as path;
import 'package:webkit_inspection_protocol/webkit_inspection_protocol.dart';

import 'capture_frames.dart';
import 'capture_store.dart';

String chromeExecutable() {
  final env = Platform.environment;
  final override = env['CHROME_EXECUTABLE'];
  if (override != null && override.isNotEmpty) return override;
  final candidates = [
    if (Platform.isMacOS)
      for (final app in ['Google Chrome', 'Chromium'])
        '/Applications/$app.app/Contents/MacOS/$app',
    if (Platform.isWindows)
      for (final root in ['LOCALAPPDATA', 'PROGRAMFILES', 'PROGRAMFILES(X86)'])
        if (env[root] case final String dir)
          path.join(dir, 'Google', 'Chrome', 'Application', 'chrome.exe'),
    if (Platform.isLinux)
      for (final dir in (env['PATH'] ?? '').split(':').where(path.isAbsolute))
        for (final name in ['google-chrome', 'chromium', 'chromium-browser'])
          path.join(dir, name),
  ];
  return candidates.firstWhere(
    (file) => File(file).existsSync(),
    orElse: () => throw const PublishingException(
      'Install Chrome or Chromium, or set CHROME_EXECUTABLE to its path.',
    ),
  );
}

const _timeout = Duration(seconds: 5);

/// Only attach to the blank tab of a new temporary profile. The debug port is
/// chosen by Chrome and recorded inside that profile before we load any game.
Future<WipConnection> _connect(Directory profile, Completer<void> stop) async {
  final portFile = File(path.join(profile.path, 'DevToolsActivePort'));
  final clock = Stopwatch()..start();
  const startupTimeout = Duration(seconds: 15);
  while (clock.elapsed < startupTimeout && !stop.isCompleted) {
    if (await portFile.exists()) {
      final port = int.tryParse(
        (await portFile.readAsLines()).firstOrNull ?? '',
      );
      if (port != null && port > 0) {
        final remaining = startupTimeout - clock.elapsed;
        if (remaining <= Duration.zero) break;
        final attemptBudget = remaining < const Duration(seconds: 2)
            ? remaining
            : const Duration(seconds: 2);
        final chrome = ChromeConnection('127.0.0.1', port);
        try {
          final tab = await chrome
              .getTab(
                (tab) => tab.type == 'page' && tab.url == 'about:blank',
                retryFor: attemptBudget,
              )
              .timeout(attemptBudget + const Duration(seconds: 1));
          if (tab != null) {
            return await tab
                .connect(
                  onError: (_) {
                    if (!stop.isCompleted) stop.complete();
                  },
                )
                .timeout(_timeout);
          }
        } on SocketException {
          // Chrome may write DevToolsActivePort slightly before listening.
        } on TimeoutException {
          // Retry until the overall startup budget expires.
        } finally {
          chrome.close();
        }
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  throw const PublishingException('Could not open a Chrome capture window.');
}

Future<Json> _send(WipConnection tab, String method, [Json? arguments]) async {
  final response = await tab.sendCommand(method, arguments).timeout(_timeout);
  return response.result ?? {};
}

// The player fills the sandboxed iframe asynchronously. Inspect only the
// gateway shell, never game script or input. Keep the game's own HTML HUD.
const _shell = r'''
(() => {
  const frame = document.querySelector('main[data-entry] iframe[title="Game"]');
  if (!frame?.srcdoc || document.hidden) return null;
  for (const dock of document.querySelectorAll('main > .dv-dock')) dock.hidden = true;
  return {active: navigator.userActivation.hasBeenActive};
})()
''';

Future<Uint8List> _jpeg(WipConnection tab) async {
  Future<Uint8List> capture(int quality) async {
    final result = await _send(tab, 'Page.captureScreenshot', {
      'format': 'jpeg',
      'quality': quality,
      'fromSurface': true,
    });
    return base64Decode(result['data'] as String);
  }

  final bytes = await capture(85);
  return bytes.length <= captureByteLimit ? bytes : capture(60);
}

Future<void> _sample(
  WipConnection tab,
  Uri preview,
  Completer<void> stop,
  CaptureFrames frames,
  Duration interval,
  Duration duration,
) async {
  await _send(tab, 'Emulation.setDeviceMetricsOverride', {
    'width': 1280,
    'height': 720,
    'deviceScaleFactor': 1,
    'mobile': false,
  });
  await _send(tab, 'Page.enable');
  final nav = await _send(tab, 'Page.navigate', {'url': preview.toString()});
  if (nav['errorText'] != null || nav['loaderId'] == null) {
    throw const PublishingException('The preview could not be loaded.');
  }

  // Multi-page games navigate through ?page=... on the same preview.
  // Require the same document on both sides of an individual capture.
  Future<String?> previewDocument() async {
    final tree = await _send(tab, 'Page.getFrameTree');
    final frame = tree['frameTree']['frame'];
    final url = Uri.parse(frame['url'] as String);
    if (url.scheme != preview.scheme ||
        url.authority != preview.authority ||
        url.path != preview.path) {
      return null;
    }
    return frame['loaderId'] as String?;
  }

  final clock = Stopwatch()..start();
  var deadline = duration;
  var interacted = false;
  var next = interval;
  while (!stop.isCompleted && next <= deadline) {
    final delay = next - clock.elapsed;
    if (delay > Duration.zero) {
      await stop.future.timeout(delay, onTimeout: () {});
    }
    if (stop.isCompleted) break;
    final document = await previewDocument();
    if (document == null) break;
    next += interval;
    final shell = await _send(tab, 'Runtime.evaluate', {
      'expression': _shell,
      'returnByValue': true,
    });
    final info = shell['result']?['value'];
    if (info == null) continue;
    if (!interacted && info['active'] == true) {
      interacted = true;
      deadline = clock.elapsed + duration;
    }
    final bytes = await _jpeg(tab);
    if (stop.isCompleted) break;
    final after = await previewDocument();
    if (after == null) break;
    if (after == document) frames.add(bytes);
  }
}

/// [headless] and the timing overrides let tests exercise the real protocol.
Future<List<Uint8List>> capturePreview(
  Uri preview, {
  bool headless = false,
  Duration interval = const Duration(seconds: 2),
  Duration duration = const Duration(seconds: 30),
}) async {
  final executable = chromeExecutable();
  final profile = await Directory.systemTemp.createTemp('devolve-capture-');
  final frames = CaptureFrames();
  final stop = Completer<void>();
  void finish([Object? _]) {
    if (!stop.isCompleted) stop.complete();
  }

  final interrupt = ProcessSignal.sigint.watch().listen(finish);
  Process? process;
  WipConnection? tab;
  try {
    process = await Process.start(executable, [
      '--user-data-dir=${profile.path}',
      '--remote-debugging-address=127.0.0.1',
      '--remote-debugging-port=0',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-extensions',
      '--disable-background-networking',
      '--disable-sync',
      '--use-mock-keychain',
      '--window-size=1280,820',
      if (headless) '--headless',
      'about:blank',
    ]);
    unawaited(process.stdout.drain<void>());
    unawaited(process.stderr.drain<void>());
    unawaited(process.exitCode.then(finish));
    tab = await _connect(profile, stop);
    tab.onClose.listen(finish);
    try {
      await _sample(tab, preview, stop, frames, interval, duration);
    } catch (_) {
      // Closing the window between samples is a normal way to finish.
      if (!stop.isCompleted && frames.candidates.isEmpty) rethrow;
    }
    return frames.candidates;
  } finally {
    await interrupt.cancel();
    if (tab != null) {
      try {
        await _send(tab, 'Browser.close').timeout(const Duration(seconds: 1));
      } catch (_) {
        // The window may have already been closed by the publisher.
      }
      await tab.close().timeout(const Duration(seconds: 1), onTimeout: () {});
    }
    if (process != null) {
      process.kill();
      await process.exitCode.timeout(
        const Duration(seconds: 3),
        onTimeout: () {
          process!.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
    }
    // Chrome helpers can finish writing the profile after the main process
    // exits. Retry only directory-not-empty errors and bound the wait.
    for (var attempt = 0; await profile.exists(); attempt++) {
      try {
        await profile.delete(recursive: true);
        break;
      } on FileSystemException catch (error) {
        if (attempt >= 4 ||
            !const {39, 66, 145}.contains(error.osError?.errorCode)) {
          rethrow;
        }
        await Future<void>.delayed(Duration(milliseconds: 50 << attempt));
      }
    }
  }
}
