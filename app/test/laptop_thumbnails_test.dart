import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/browse/laptop_file_browser.dart';
import 'package:vidyut/src/browse/laptop_thumbnails.dart';

void main() {
  test('answers with no picture when the fetch fails in any way', () async {
    final loader = LaptopThumbnailLoader(
      _Thumbnails((_) async => throw StateError('decode')),
    );

    expect(
      await loader.load('0', 'a.jpg').timeout(const Duration(seconds: 1)),
      isNull,
    );
    expect(loader.has('0', 'a.jpg'), isFalse, reason: 'worth asking again');
  });

  test('fetches a picture once for everyone who wants it', () async {
    final gate = Completer<void>();
    final files = _Thumbnails((_) async {
      await gate.future;
      return BrowseThumbnail(Uint8List(3));
    });
    final loader = LaptopThumbnailLoader(files);

    final wanted = [loader.load('0', 'a.jpg'), loader.load('0', 'a.jpg')];
    gate.complete();

    expect((await Future.wait(wanted)).map((bytes) => bytes?.length), [3, 3]);
    expect(files.asked, ['a.jpg']);
  });

  test('keeps pictures up to its budget and drops the oldest first', () async {
    final loader = LaptopThumbnailLoader(
      _Thumbnails((_) async => BrowseThumbnail(Uint8List(400))),
      memoryBudgetBytes: 1000,
    );

    // Asked for twice at once, which must count against the budget once.
    await Future.wait([loader.load('0', 'a'), loader.load('0', 'a')]);
    await loader.load('0', 'b');
    expect(loader.has('0', 'a'), isTrue);

    await loader.load('0', 'c');
    expect(loader.has('0', 'a'), isFalse);
    expect(loader.has('0', 'b'), isTrue);
  });
}

class _Thumbnails implements LaptopFiles {
  _Thumbnails(this.answer);

  final Future<BrowseThumbnail?> Function(String path) answer;
  final asked = <String>[];

  @override
  Future<BrowseThumbnail?> thumbnail(
    String root,
    String path, {
    bool large = false,
  }) {
    asked.add(path);
    return answer(path);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
