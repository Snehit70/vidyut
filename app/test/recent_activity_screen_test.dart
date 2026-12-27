import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vidyut/src/activity/last_activity.dart';
import 'package:vidyut/src/activity/recent_activity_screen.dart';
import 'package:vidyut/src/design/theme.dart';

void main() {
  testWidgets('preserves direction in failed activity labels', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: RecentActivityScreen(
          activities: [
            LastActivity(
              direction: ActivityDirection.received,
              summary: 'image',
              counterpart: 'laptop',
              timestamp: DateTime.now(),
              outcome: ActivityOutcome.failed,
            ),
          ],
          deviceName: 'laptop',
          onCopy: (_) async {},
        ),
      ),
    );

    expect(find.text('Failed from laptop'), findsOneWidget);
    expect(find.byTooltip('Retry transfer'), findsNothing);
  });

  testWidgets('shows factual presentation data and copy affordance', (
    tester,
  ) async {
    var copied = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: RecentActivityScreen(
          activities: [
            LastActivity(
              direction: ActivityDirection.received,
              summary: 'image (1.2 MB)',
              title: 'IMG_1421.jpg',
              detail: '1.2 MB  •  image/jpeg',
              counterpart: 'laptop',
              timestamp: DateTime.now(),
            ),
          ],
          deviceName: 'laptop',
          onCopy: (_) async => copied = true,
        ),
      ),
    );

    await tester.pumpAndSettle();
    expect(find.text('IMG_1421.jpg'), findsOneWidget);
    expect(find.text('Received from laptop'), findsOneWidget);
    await tester.tap(find.text('Copy image'));
    expect(copied, isTrue);
  });

  testWidgets('keeps file transfers out of recent activity', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: RecentActivityScreen(
          activities: [
            LastActivity(
              direction: ActivityDirection.sent,
              summary: '2 files (with issues)',
              counterpart: 'laptop',
              timestamp: DateTime.now(),
              payloadId: 'transfer-1',
              outcome: ActivityOutcome.failed,
              retryable: true,
            ),
          ],
          deviceName: 'laptop',
          onCopy: (_) async {},
        ),
      ),
    );

    expect(find.text('No activity yet'), findsOneWidget);
    expect(
      find.text(
        'Copy something to the clipboard. File transfers live in Files.',
      ),
      findsOneWidget,
    );
    expect(find.text('Try again'), findsNothing);
  });

  testWidgets('opens image previews from the thumbnail action', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: RecentActivityScreen(
          activities: [
            LastActivity(
              direction: ActivityDirection.sent,
              summary: 'screenshot (342.9 KB)',
              title: 'Screenshot.jpg',
              counterpart: 'laptop',
              timestamp: DateTime.now(),
              previewPath: '/tmp/missing-preview.jpg',
            ),
          ],
          deviceName: 'laptop',
          onCopy: (_) async {},
        ),
      ),
    );

    await tester.tap(find.text('View preview'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Close preview'), findsOneWidget);
    expect(find.text('Screenshot.jpg'), findsNWidgets(2));
  });

  testWidgets(
    'substitutes the screen device name for the generic laptop token',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildVidyutTheme(),
          home: RecentActivityScreen(
            activities: [
              LastActivity(
                direction: ActivityDirection.received,
                summary: 'text (4 chars)',
                counterpart: 'laptop',
                timestamp: DateTime.now(),
              ),
            ],
            deviceName: 'fedora',
            onCopy: (_) async {},
          ),
        ),
      );

      expect(find.text('Received from fedora'), findsOneWidget);
    },
  );

  testWidgets('keeps a real hostname even when the screen name differs', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: RecentActivityScreen(
          activities: [
            LastActivity(
              direction: ActivityDirection.received,
              summary: 'text (4 chars)',
              counterpart: 'desk',
              timestamp: DateTime.now(),
            ),
          ],
          deviceName: 'fedora',
          onCopy: (_) async {},
        ),
      ),
    );

    expect(find.text('Received from desk'), findsOneWidget);
    expect(find.text('Received from fedora'), findsNothing);
  });

  testWidgets('builds only the rows in view of a long timeline', (
    tester,
  ) async {
    final now = DateTime.now();
    await tester.pumpWidget(
      MaterialApp(
        home: RecentActivityScreen(
          activities: [
            for (var i = 0; i < 500; i++)
              LastActivity(
                direction: ActivityDirection.received,
                summary: 'text (4 chars)',
                excerpt: 'copy $i',
                counterpart: 'laptop',
                timestamp: now.subtract(Duration(days: i)),
              ),
          ],
          onCopy: (_) async {},
        ),
      ),
    );
    expect(find.text('1 shared today'), findsOneWidget);
    expect(find.text('Copy text').evaluate().length, lessThan(15));

    // The first frames still have route and focus work to finish.
    await tester.pumpAndSettle();
    final rebuilt = <String>[];
    debugOnRebuildDirtyWidget = (element, _) =>
        rebuilt.add('${element.widget.runtimeType}');
    try {
      // Rows carry clock times, so passing time changes nothing here.
      await tester.pump(const Duration(seconds: 30));
      await tester.pump(const Duration(seconds: 30));
    } finally {
      debugOnRebuildDirtyWidget = null;
    }
    expect(rebuilt, isEmpty);

    await tester.scrollUntilVisible(find.text('“copy 40”'), 600);
    expect(find.text('“copy 40”'), findsOneWidget);
  });

  testWidgets('decodes previews at the size they are shown', (tester) async {
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final file = File(
      '${Directory.systemTemp.createTempSync('vidyut_preview').path}/wide.png',
    );
    addTearDown(() => file.parent.deleteSync(recursive: true));
    await tester.runAsync(() async {
      final recorder = ui.PictureRecorder();
      Canvas(recorder).drawColor(Colors.teal, BlendMode.src);
      final image = await recorder.endRecording().toImage(2000, 1000);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      file.writeAsBytesSync(png!.buffer.asUint8List());
    });

    await tester.pumpWidget(
      MaterialApp(
        home: RecentActivityScreen(
          activities: [
            LastActivity(
              direction: ActivityDirection.sent,
              summary: 'screenshot',
              counterpart: 'laptop',
              timestamp: DateTime.now(),
              previewPath: file.path,
            ),
          ],
          onCopy: (_) async {},
        ),
      ),
    );
    RawImage thumbnail() => tester.widget<RawImage>(find.byType(RawImage));
    for (var i = 0; i < 50 && thumbnail().image == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }

    // The shorter side fills 72 logical pixels, so nothing is stretched.
    expect(thumbnail().image!.height, 144);
    expect(thumbnail().image!.width, 288);
  });
}
