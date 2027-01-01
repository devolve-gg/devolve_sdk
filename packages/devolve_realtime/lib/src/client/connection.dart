import 'dart:typed_data';

/// Bidirectional message transport. Implementations own platform socket handles.
abstract interface class GameConnection {
  Stream<Uint8List> get messages;
  bool get open;
  int? get closeCode;
  String? get closeReason;
  void send(Uint8List bytes);
  Future<void> close([int? code, String? reason]);
}
