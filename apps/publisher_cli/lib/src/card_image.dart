import 'dart:typed_data';

import 'package:devolve_publishing/devolve_publishing.dart';
import 'package:image/image.dart' as image;

/// A 2x derivative for the 64px hub card. Keep original listing art intact.
/// Skip small, animated or very large sources, and never block publication
/// when the local image codec cannot decode an otherwise valid listing.
HubImage? cardImage(HubImage? source) {
  if (source == null || source.bytes.length < 16384) return null;
  try {
    final data = Uint8List.fromList(source.bytes);
    final decoder = image.findDecoderForData(data);
    final info = decoder?.startDecode(data);
    if (info == null ||
        info.numFrames != 1 ||
        info.width * info.height > 16000000 ||
        (info.width == 128 && info.height == 128) ||
        info.width < 128 ||
        info.height < 128)
      return null;
    final original = decoder!.decodeFrame(0);
    if (original == null) return null;
    final art = image.copyResizeCropSquare(
      image.bakeOrientation(original),
      size: 128,
      interpolation: image.Interpolation.average,
    );
    // Do not propagate camera metadata or unrelated frames.
    final clean = image.Image(
      width: 128,
      height: 128,
      numChannels: art.hasAlpha ? 4 : 3,
    );
    image.compositeImage(clean, art);
    final encoded = clean.hasAlpha
        ? image.encodePng(clean)
        : image.encodeJpg(clean, quality: 82);
    if (encoded.length >= data.length || encoded.length > maxCardImageBytes)
      return null;
    return HubImage(
      encoded,
      mimeType: clean.hasAlpha ? 'image/png' : 'image/jpeg',
    );
  } catch (_) {
    return null;
  }
}
