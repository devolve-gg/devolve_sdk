import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

typedef Message = Map<String, Object?>;

@JS('Object.is')
external bool sameWindow(JSAny? source, JSAny? target);

Message? messageData(JSAny? data) {
  final value = data.dartify();
  return value is Map ? Map<String, Object?>.from(value) : null;
}

void listen(
  web.EventTarget target,
  String type,
  FutureOr<void> Function(web.Event) handle,
) {
  target.addEventListener(
    type,
    ((web.Event event) => unawaited(Future.sync(() => handle(event)))).toJS,
  );
}

class GameFailure implements Exception {
  const GameFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

const storageAreas = ['localStorage', 'sessionStorage'];

Map<String, String> readEntries(Object? raw) => {
  if (raw is List)
    for (final row in raw)
      if (row is List &&
          row.length == 2 &&
          row[0] is String &&
          row[1] is String)
        row[0] as String: row[1] as String,
};

int storageSize(Map<String, String> entries) => entries.entries.fold(
  0,
  (sum, entry) => sum + entry.key.length + entry.value.length,
);
