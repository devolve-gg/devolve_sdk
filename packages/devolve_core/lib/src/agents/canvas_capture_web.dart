import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

const _pngDataPrefix = 'data:image/png;base64,';

/// Captures a PNG screenshot strictly from the provided [HTMLCanvasElement],
/// downscaling Retina/high-DPI canvases so they stay compact for MCP agents.
Uint8List captureCanvasPng(Object canvas, {int maxWidth = 1280}) {
  if (maxWidth <= 0) {
    throw ArgumentError.value(maxWidth, 'maxWidth', 'Must be positive');
  }
  final jsValue = canvas as JSAny?;
  if (jsValue == null || !jsValue.isA<web.HTMLCanvasElement>()) {
    throw ArgumentError.value(
      canvas,
      'canvas',
      'Expected an HTMLCanvasElement',
    );
  }
  final source = jsValue as web.HTMLCanvasElement;
  final width = source.width;
  final height = source.height;
  if (width <= 0 || height <= 0) {
    throw StateError('Cannot capture a canvas with zero width or height');
  }

  final String dataUrl;
  if (width > maxWidth) {
    final targetHeight = (height * maxWidth / width).round().clamp(1, height);
    final offscreen = web.HTMLCanvasElement()
      ..width = maxWidth
      ..height = targetHeight;
    final ctx = offscreen.getContext('2d') as web.CanvasRenderingContext2D?;
    if (ctx == null) {
      throw StateError('Unable to acquire 2D canvas context for downscaling');
    }
    ctx.drawImage(source, 0, 0, maxWidth, targetHeight);
    dataUrl = offscreen.toDataURL('image/png');
  } else {
    dataUrl = source.toDataURL('image/png');
  }

  if (!dataUrl.startsWith(_pngDataPrefix)) {
    throw const FormatException('Canvas did not produce a PNG data URL');
  }
  return Uint8List.fromList(
    base64Decode(dataUrl.substring(_pngDataPrefix.length)),
  );
}
