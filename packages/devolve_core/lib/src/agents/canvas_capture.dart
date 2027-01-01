import 'dart:typed_data';

/// Captures a PNG screenshot from a browser canvas element.
/// On non-web platforms, games should supply a `captureViewport` callback.
Uint8List captureCanvasPng(Object canvas, {int maxWidth = 1280}) {
  throw UnsupportedError(
    'Automatic HTMLCanvasElement capture is only available in browser builds; '
    'supply captureViewport on non-web platforms.',
  );
}
