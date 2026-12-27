import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/transfer/transfer_files_thumbnail.dart';

void main() {
  const channel = MethodChannel('vidyut/files');
  late List<String> asked;
  late Completer<void>? gate;

  setUp(() {
    asked = [];
    gate = null;
    TestWidgetsFlutterBinding.ensureInitialized();
    imageCache
      ..clear()
      ..clearLiveImages();
  });

  void answer(WidgetTester tester, Uint8List Function(String uri) bytes) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      final uri = (call.arguments as Map)['uri'] as String;
      final offset = (call.arguments as Map)['offset'] as int;
      asked.add(uri);
      await gate?.future;
      final all = bytes(uri);
      return offset >= all.length ? Uint8List(0) : all.sublist(offset);
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
  }

  Widget row(Iterable<int> shown) => MaterialApp(
    home: Row(
      children: [
        for (final index in shown)
          SourceThumbnail(
            key: ValueKey(index),
            uri: 'content://photos/$index',
            size: _png.length,
            fallback: const Icon(Icons.image_outlined),
          ),
      ],
    ),
  );

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump();
    }
  }

  testWidgets('draws the picture and does not read it again on return', (
    tester,
  ) async {
    answer(tester, (_) => _png);
    await tester.pumpWidget(row([0]));
    expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    await settle(tester);
    expect(find.byIcon(Icons.image_outlined), findsNothing);
    expect(asked, hasLength(1));

    await tester.pumpWidget(row([]));
    await tester.pumpWidget(row([0]));
    await settle(tester);
    expect(find.byIcon(Icons.image_outlined), findsNothing);
    expect(asked, hasLength(1));
  });

  testWidgets('reads two at a time and skips rows that scrolled away', (
    tester,
  ) async {
    gate = Completer<void>();
    answer(tester, (_) => _png);
    await tester.pumpWidget(row([0, 1, 2, 3, 4, 5]));
    await tester.pump();
    expect(asked, hasLength(2));

    await tester.pumpWidget(row([5]));
    gate!.complete();
    await settle(tester);

    expect(asked, hasLength(3));
    expect(asked.last, 'content://photos/5');
    expect(find.byIcon(Icons.image_outlined), findsNothing);
  });

  testWidgets('shows the icon when the source is gone, then asks again', (
    tester,
  ) async {
    answer(tester, (_) => Uint8List(0));
    await tester.pumpWidget(row([0]));
    await settle(tester);
    expect(find.byIcon(Icons.image_outlined), findsOneWidget);
    expect(tester.takeException(), isNull);

    answer(tester, (_) => _png);
    await tester.pumpWidget(row([]));
    await tester.pumpWidget(row([0]));
    await settle(tester);
    expect(find.byIcon(Icons.image_outlined), findsNothing);
  });
}

final _png = base64.decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
  '60e6kgAAAABJRU5ErkJggg==',
);
