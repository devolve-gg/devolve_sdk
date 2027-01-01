import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:image/image.dart' as image;

import 'capture_store.dart';

/// Compare a grid of RGB samples so JPEG noise and small variations of a
/// stationary screen don't crowd the gallery. No assumptions about the game.
class CaptureFrames {
  final _frames = <Uint8List>[];
  final _samples = <Uint8List>[];

  bool add(Uint8List bytes) {
    if (bytes.isEmpty || bytes.length > captureByteLimit) return false;
    final frame = image.decodeJpg(bytes);
    if (frame == null) return false;
    const columns = 128, rows = 72;
    final samples = Uint8List(columns * rows * 3);
    var offset = 0;
    for (var row = 0; row < rows; row++) {
      for (var col = 0; col < columns; col++) {
        final pixel = frame.getPixel(
          (2 * col + 1) * frame.width ~/ (2 * columns),
          (2 * row + 1) * frame.height ~/ (2 * rows),
        );
        samples[offset++] = pixel.r.toInt();
        samples[offset++] = pixel.g.toInt();
        samples[offset++] = pixel.b.toInt();
      }
    }
    // A flat colour, including a saturated one, is a blank frame.
    var contrast = 0;
    for (var i = 0; i < samples.length; i++) {
      if ((samples[i] - samples[i % 3]).abs() > 16) contrast++;
    }
    if (contrast < 30) return false;
    for (final other in _samples) {
      var changed = 0;
      for (var i = 0; i < samples.length; i++) {
        if ((samples[i] - other[i]).abs() > 24) changed++;
      }
      if (changed < 12) return false;
    }
    _samples.add(samples);
    _frames.add(bytes);
    return true;
  }

  // Spread the choices over the entire session, including late gameplay.
  List<Uint8List> get candidates => _frames.length <= maxScreenshots
      ? List.unmodifiable(_frames)
      : [
          for (var i = 0; i < maxScreenshots; i++)
            _frames[(i * (_frames.length - 1) / (maxScreenshots - 1)).round()],
        ];
}
