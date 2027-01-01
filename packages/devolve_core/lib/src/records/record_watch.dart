// AGPL-3.0-only with the client SDK additional permission in the repository LICENSE.

part of 'public_records.dart';

Stream<PlayerRecord?> _watchRecord(
  Future<PlayerRecord?> Function(Future<void> abort) read,
  Duration interval,
) {
  if (interval <= Duration.zero) {
    throw ArgumentError.value(interval, 'interval');
  }
  const timeout = Duration(seconds: 15);
  final maxDelay = interval > const Duration(seconds: 30)
      ? interval
      : const Duration(seconds: 30);
  late final StreamController<PlayerRecord?> controller;
  Timer? timer;
  Completer<void>? pending;
  var cancelled = false, initialized = false;
  String? lastCid;
  var delay = interval;

  Future<void> poll() async {
    if (cancelled || controller.isPaused || pending != null) return;
    final abort = pending = Completer<void>();
    try {
      final row = await read(abort.future).timeout(
        timeout,
        onTimeout: () {
          if (!abort.isCompleted) abort.complete();
          throw TimeoutException('Public record read timed out.', timeout);
        },
      );
      if (cancelled) return;
      if (!initialized || row?.cid != lastCid) {
        initialized = true;
        lastCid = row?.cid;
        controller.add(row);
      }
      delay = interval;
    } catch (error, stack) {
      if (cancelled) return;
      controller.addError(error, stack);
      final doubled = delay * 2;
      delay = doubled < maxDelay ? doubled : maxDelay;
    } finally {
      pending = null;
      if (!cancelled && !controller.isPaused) timer = Timer(delay, poll);
    }
  }

  controller = StreamController<PlayerRecord?>(
    onListen: poll,
    onPause: () => timer?.cancel(),
    onResume: poll,
    onCancel: () {
      cancelled = true;
      timer?.cancel();
      final abort = pending;
      if (abort != null && !abort.isCompleted) abort.complete();
    },
  );
  return controller.stream;
}
