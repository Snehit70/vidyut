import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:vidyut/src/debug/debug_log.dart';
import 'package:vidyut/src/debug/debug_log_screen.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('keeps entries in order and evicts the oldest past capacity', () {
    final log = DebugLog(capacity: 3);

    for (var i = 1; i <= 5; i++) {
      log.add('test', 'event $i');
    }

    expect(log.entries.map((entry) => entry.message), [
      'event 3',
      'event 4',
      'event 5',
    ]);
  });

  test('notifies listeners on add and clear', () {
    final log = DebugLog();
    var notifications = 0;
    log.addListener(() => notifications++);

    log.add('test', 'one');
    log.clear();
    log.clear(); // already empty: no notification

    expect(notifications, 2);
    expect(log.entries, isEmpty);
  });

  testWidgets('debug log screen renders entries newest first and clears', (
    tester,
  ) async {
    final log = DebugLog();
    log.add('connection', 'Status: connected');
    log.add('receive', 'text (1.2 KB) from laptop', isError: false);
    log.add('service', 'Relay socket error: refused', isError: true);

    await tester.pumpWidget(MaterialApp(home: DebugLogScreen(log: log)));

    expect(find.text('Status: connected'), findsOneWidget);
    expect(find.text('Relay socket error: refused'), findsOneWidget);
    final firstTileTop = tester.getTopLeft(
      find.text('Relay socket error: refused'),
    );
    final lastTileTop = tester.getTopLeft(find.text('Status: connected'));
    expect(firstTileTop.dy, lessThan(lastTileTop.dy));

    await tester.tap(find.byTooltip('Clear log'));
    await tester.pump();
    expect(find.text('Clear diagnostics?'), findsOneWidget);
    await tester.tap(find.text('Clear diagnostics'));
    await tester.pumpAndSettle();

    expect(find.text('No debug events yet.'), findsOneWidget);

    log.add('send', 'Published to relay.');
    await tester.pump();

    expect(find.text('Published to relay.'), findsOneWidget);
  });

  test('persists entries and exports a support report', () async {
    final first = DebugLog();
    first.add('connection', 'Status: connected');
    await Future<void>.delayed(Duration.zero);

    final restored = DebugLog();
    await restored.load();

    expect(restored.entries.single.message, 'Status: connected');
    expect(restored.exportText(), contains('[connection] Status: connected'));
  });

  test('skips malformed persisted rows without aborting startup', () async {
    SharedPreferences.setMockInitialValues({
      'vidyut.debug.log.v1': [
        jsonEncode({
          'timestamp': 123,
          'category': 'damaged',
          'message': 'wrong timestamp type',
        }),
        jsonEncode({
          'timestamp': '2026-07-28T00:00:00.000Z',
          'category': 'connection',
          'message': 'Status: connected',
        }),
      ],
    });

    final restored = DebugLog();
    await restored.load();

    expect(restored.entries, hasLength(1));
    expect(restored.entries.single.message, 'Status: connected');
  });

  test('puts events logged while loading after the stored ones', () async {
    SharedPreferences.setMockInitialValues({
      'vidyut.debug.log.v1': [
        for (final message in ['old 1', 'old 2'])
          jsonEncode({
            'timestamp': '2026-07-28T00:00:00.000Z',
            'category': 'connection',
            'message': message,
          }),
      ],
    });

    final log = DebugLog();
    final loading = log.load();
    log.add('connection', 'new');
    await loading;

    expect(log.entries.map((entry) => entry.message), [
      'old 1',
      'old 2',
      'new',
    ]);

    await pumpEventQueue();
    final restored = DebugLog();
    await restored.load();
    expect(restored.entries.map((entry) => entry.message), [
      'old 1',
      'old 2',
      'new',
    ]);
  });

  test('a burst of events ends with all of them stored', () async {
    final log = DebugLog(capacity: 50);
    for (var i = 0; i < 80; i++) {
      log.add('test', 'event $i');
    }
    await pumpEventQueue();

    final restored = DebugLog(capacity: 50);
    await restored.load();
    expect(
      restored.entries.map((entry) => entry.message),
      log.entries.map((entry) => entry.message),
    );
    expect(restored.entries, hasLength(50));
  });

  testWidgets('category filters take taps across the 48 dp strip', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final log = DebugLog()
      ..add('connection', 'Status: connected')
      ..add('receive', 'text from laptop');
    await tester.pumpWidget(MaterialApp(home: DebugLogScreen(log: log)));

    final strip = tester.getRect(find.byType(ListView).first);
    final pill = tester.getRect(find.text('receive').first);
    await tester.tapAt(Offset(pill.center.dx, strip.top + 2));
    await tester.pumpAndSettle();

    expect(find.text('Status: connected'), findsNothing);
    expect(
      tester.getSemantics(find.text('receive').first),
      isSemantics(
        label: 'receive',
        isButton: true,
        isSelected: true,
        hasTapAction: true,
      ),
    );
    semantics.dispose();
  });
}
