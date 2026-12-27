import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:vidyut_files/vidyut_files.dart';

/// Larger pictures are not worth reading in full for a 48 px square.
const sourceThumbnailLimit = 4 * 1024 * 1024;
const _readChunk = 1024 * 1024;
const _concurrentReads = 2;

/// A thumbnail for a file the phone sent from a content URI. The access to it
/// may have been released, so any failure leaves [fallback].
///
/// The picture lives in the image cache at thumbnail size, so the megabytes it
/// was read from are let go and scrolling back does not read them again.
class SourceThumbnail extends StatefulWidget {
  const SourceThumbnail({
    super.key,
    required this.uri,
    required this.size,
    required this.fallback,
  });

  final String uri;
  final int size;
  final Widget fallback;

  @override
  State<SourceThumbnail> createState() => _SourceThumbnailState();
}

class _SourceThumbnailState extends State<SourceThumbnail> {
  @override
  void initState() {
    super.initState();
    _SourceImage.show(widget.uri);
  }

  @override
  void didUpdateWidget(SourceThumbnail old) {
    super.didUpdateWidget(old);
    if (old.uri == widget.uri) return;
    _SourceImage.show(widget.uri);
    _SourceImage.hide(old.uri);
  }

  @override
  void dispose() {
    _SourceImage.hide(widget.uri);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Image(
    image: ResizeImage(_SourceImage(widget.uri, widget.size), width: 144),
    fit: BoxFit.cover,
    width: 48,
    height: 48,
    gaplessPlayback: true,
    excludeFromSemantics: true,
    frameBuilder: (_, child, frame, _) =>
        frame == null ? Center(child: widget.fallback) : child,
    errorBuilder: (_, _, _) => Center(child: widget.fallback),
  );
}

@immutable
class _SourceImage extends ImageProvider<_SourceImage> {
  const _SourceImage(this.uri, this.size);

  final String uri;
  final int size;

  /// How many thumbnails on screen show each URI. A read whose rows have all
  /// scrolled away stops instead of holding up the ones in view.
  static final _shown = <String, int>{};
  static var _reading = 0;
  static final _waiting = Queue<Completer<void>>();

  static void show(String uri) =>
      _shown.update(uri, (count) => count + 1, ifAbsent: () => 1);

  static void hide(String uri) {
    final left = (_shown[uri] ?? 1) - 1;
    if (left <= 0) {
      _shown.remove(uri);
    } else {
      _shown[uri] = left;
    }
  }

  @override
  Future<_SourceImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    _SourceImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    if (_reading >= _concurrentReads) {
      final turn = Completer<void>();
      // Newest first: what is on screen now beats what was scrolled past.
      _waiting.addLast(turn);
      await turn.future;
    } else {
      _reading++;
    }
    final Uint8List bytes;
    try {
      bytes = await _read();
    } finally {
      // Hand the slot straight to the next read, if any.
      if (_waiting.isEmpty) {
        _reading--;
      } else {
        _waiting.removeLast().complete();
      }
    }
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  Future<Uint8List> _read() async {
    const files = VidyutFiles();
    final builder = BytesBuilder(copy: false);
    while (builder.length < size) {
      // Failing drops the entry from the image cache, so the row asks again
      // when it comes back.
      if (!_shown.containsKey(uri)) throw StateError('No longer shown.');
      final chunk = await files.readSourceAt(
        uri,
        offset: builder.length,
        length: _readChunk,
      );
      if (chunk.isEmpty) break;
      builder.add(chunk);
    }
    if (builder.isEmpty) throw StateError('The source is empty.');
    return builder.takeBytes();
  }

  @override
  bool operator ==(Object other) =>
      other is _SourceImage && other.uri == uri && other.size == size;

  @override
  int get hashCode => Object.hash(uri, size);
}
