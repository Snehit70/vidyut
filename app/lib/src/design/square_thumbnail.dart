import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

/// Decodes [image] only as large as a [BoxFit.cover] square of [side] physical
/// pixels needs. A phone screenshot at full size is some 10 MB of pixels, so
/// a short list of them would fill the image cache for good.
///
/// `cacheWidth` cannot do this alone: it does not know which way round the
/// picture is, and a landscape one would come out too short and blurry.
@immutable
class SquareThumbnail extends ImageProvider<SquareThumbnail> {
  const SquareThumbnail(this.image, {required this.side});

  final FileImage image;
  final int side;

  @override
  Future<SquareThumbnail> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    SquareThumbnail key,
    ImageDecoderCallback decode,
  ) {
    // Wrapping a provider is what ResizeImage does, from inside the framework.
    // ignore: invalid_use_of_protected_member
    final completer = image.loadImage(
      image,
      (buffer, {getTargetSize}) => decode(
        buffer,
        getTargetSize: (width, height) {
          final shorter = width < height ? width : height;
          if (shorter <= side) return const ui.TargetImageSize();
          final scale = side / shorter;
          return ui.TargetImageSize(
            width: (width * scale).ceil(),
            height: (height * scale).ceil(),
          );
        },
      ),
    );
    // As ResizeImage does: a failure must not be what the cache remembers.
    completer.addEphemeralErrorListener((_, _) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
    });
    return completer;
  }

  @override
  bool operator ==(Object other) =>
      other is SquareThumbnail && other.image == image && other.side == side;

  @override
  int get hashCode => Object.hash(image, side);
}
