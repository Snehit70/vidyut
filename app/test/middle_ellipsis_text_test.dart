import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/shared/middle_ellipsis_text.dart';

void main() {
  Future<String> shown(WidgetTester tester, String name, double width) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: width,
            child: MiddleEllipsisText(
              name,
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ),
      ),
    );
    return tester.widget<Text>(find.byType(Text)).data!;
  }

  /// The longest shortened form that fits, found by trying them all.
  String expected(WidgetTester tester, String name, double width) {
    final style = tester.widget<RichText>(find.byType(RichText)).text.style!;
    bool fits(String text) {
      final painter = TextPainter(
        text: TextSpan(text: text, style: style),
        textDirection: TextDirection.ltr,
        maxLines: 1,
      )..layout();
      final fits = painter.width <= width;
      painter.dispose();
      return fits;
    }

    String shorten(int kept) {
      final tail = (kept + 1) ~/ 2 + (kept > 8 ? 2 : 0);
      final head = kept - tail < 0 ? 0 : kept - tail;
      return '${name.substring(0, head)}…'
          '${name.substring(name.length - tail)}';
    }

    if (fits(name)) return name;
    for (var kept = name.length - 1; kept > 1; kept--) {
      if (fits(shorten(kept))) return shorten(kept);
    }
    return shorten(1);
  }

  testWidgets('keeps as many characters as fit, at every width', (
    tester,
  ) async {
    const name = 'Screenshot_20261022_184512_a_rather_long_name_for_it.png';
    for (var width = 10.0; width < 800; width += 37) {
      expect(
        await shown(tester, name, width),
        expected(tester, name, width),
        reason: 'at width $width',
      );
    }
  });

  testWidgets('never cuts an emoji in half', (tester) async {
    final name = '${'📷🎉' * 20}.jpg';
    for (var width = 40.0; width < 400; width += 7) {
      final text = await shown(tester, name, width);
      expect(tester.takeException(), isNull, reason: 'at width $width');
      expect(
        text.runes.where((rune) => rune >= 0xD800 && rune <= 0xDFFF),
        isEmpty,
        reason: 'at width $width',
      );
    }
  });

  testWidgets('measures again only when something it depends on changes', (
    tester,
  ) async {
    const name = 'Screenshot_20261022_184512_a_rather_long_name_for_it.png';
    final before = await shown(tester, name, 200);
    expect(await shown(tester, name, 200), same(before));
    expect(await shown(tester, name, 300), isNot(before));
    expect(await shown(tester, 'short', 300), 'short');
  });
}
