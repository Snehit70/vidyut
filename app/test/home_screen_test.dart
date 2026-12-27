import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vidyut/src/activity/last_activity.dart';
import 'package:vidyut/src/design/theme.dart';
import 'package:vidyut/src/home/home_screen.dart';
import 'package:vidyut/src/settings/clipboard_pause.dart';
import 'package:vidyut/src/shared/relay_connection.dart';
import 'package:vidyut/src/shared/wire.dart';

void main() {
  testWidgets('prioritizes sync, sending files, and latest activity', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var filesOpened = false;
    var settingsOpened = false;
    var activityOpened = false;
    var detailsOpened = false;
    var sendClipboardPressed = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          lastActivity: LastActivity(
            direction: ActivityDirection.received,
            summary: 'text (42 chars)',
            counterpart: 'laptop',
            timestamp: DateTime.now(),
          ),
          onOpenFiles: () => filesOpened = true,
          onOpenSettings: () => settingsOpened = true,
          onOpenRecentActivity: () => activityOpened = true,
          onOpenConnectionDetails: () => detailsOpened = true,
          onSendClipboard: () => sendClipboardPressed = true,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Ready'), findsOneWidget);
    expect(find.text('Send clipboard or link'), findsOneWidget);
    expect(find.text('Latest activity'), findsOneWidget);
    expect(find.text('text (42 chars) from laptop · just now'), findsOneWidget);
    expect(find.text('Setup'), findsNothing);
    expect(find.text('Desk laptop'), findsNothing);
    expect(find.text('192.168.1.20:17321'), findsNothing);
    expect(find.byType(NavigationBar), findsNothing);

    await tester.tap(find.text('Send clipboard or link'));
    await tester.tap(find.byTooltip('Files'));
    await tester.tap(find.byTooltip('Settings'));
    await tester.tap(find.text('Latest activity'));
    await tester.tap(find.text('Ready'));

    expect(sendClipboardPressed, isTrue);
    expect(filesOpened, isTrue);
    expect(settingsOpened, isTrue);
    expect(activityOpened, isTrue);
    expect(detailsOpened, isTrue);
  });

  testWidgets('exposes latest activity as a tappable semantics node', (
    tester,
  ) async {
    final semanticsHandle = tester.ensureSemantics();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          lastActivity: LastActivity(
            direction: ActivityDirection.received,
            summary: 'text (42 chars)',
            counterpart: 'laptop',
            timestamp: DateTime.now(),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    final semantics = tester.getSemantics(
      find.bySemanticsLabel(
        'Latest activity. text (42 chars) from laptop · just now',
      ),
    );
    expect(
      semantics.getSemanticsData().hasAction(ui.SemanticsAction.tap),
      isTrue,
    );
    semanticsHandle.dispose();
  });

  testWidgets('a screen reader can open connection details from the status', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    var opened = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.offline,
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () => opened = true,
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    tester.semantics.tap(find.semantics.byLabel(RegExp('^Offline')));
    expect(opened, isTrue);
    semantics.dispose();
  });

  testWidgets('uses a navigation rail on expanded widths', (tester) async {
    tester.view.physicalSize = const Size(900, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    var filesOpened = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          onOpenFiles: () => filesOpened = true,
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Files'), findsOneWidget);
    expect(find.byTooltip('Files'), findsNothing);
    expect(
      find.text('Send a file or copy something to get started.'),
      findsOneWidget,
    );
    expect(find.text('Nothing shared yet'), findsNothing);

    await tester.tap(find.text('Files'));
    expect(filesOpened, isTrue);
  });

  testWidgets('labels a connected but degraded clipboard path precisely', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'degraded',
            relayName: 'Desk laptop',
            clipboardStatus: 'degraded',
            clipboardError: 'Clipboard watcher is unavailable.',
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sync needs attention'), findsOneWidget);
    expect(find.text('Needs attention'), findsNothing);
    expect(
      find.text('Connected, but automatic clipboard sync needs recovery.'),
      findsOneWidget,
    );
  });

  testWidgets('shows a pause on either side as Sync paused', (tester) async {
    Future<void> pump({
      PhoneClipboardPause phone = const PhoneClipboardPause.off(),
      bool laptopPaused = false,
      String clipboardStatus = 'ok',
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: buildVidyutTheme(),
          home: HomeScreen(
            connectionStatus: ConnectionStatus.connected,
            relayHealth: RelayHealth(
              status: 'ok',
              relayName: 'Desk laptop',
              clipboardStatus: clipboardStatus,
              clipboardPaused: laptopPaused,
            ),
            clipboardPause: phone,
            onOpenFiles: () {},
            onOpenSettings: () {},
            onOpenRecentActivity: () {},
            onOpenConnectionDetails: () {},
            onSendClipboard: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    await pump(phone: const PhoneClipboardPause.untilResumed());
    expect(find.text('Sync paused'), findsOneWidget);
    expect(
      find.text(
        'Clipboard sync is paused on this phone until you resume it. '
        'Files still move.',
      ),
      findsOneWidget,
    );

    await pump(laptopPaused: true);
    expect(find.textContaining('paused on the laptop'), findsOneWidget);

    // A pause that has run out reads as Ready again.
    await pump(
      phone: PhoneClipboardPause.until(
        DateTime.now().subtract(const Duration(minutes: 1)),
      ),
    );
    expect(find.text('Ready'), findsOneWidget);

    // Recovery outranks a pause.
    await pump(
      phone: const PhoneClipboardPause.untilResumed(),
      clipboardStatus: 'degraded',
    );
    expect(find.text('Sync needs attention'), findsOneWidget);
  });

  testWidgets('renders searching and offline states in both themes', (
    tester,
  ) async {
    for (final theme in [buildVidyutTheme(), buildVidyutDarkTheme()]) {
      for (final entry in {
        ConnectionStatus.searching: 'Searching',
        ConnectionStatus.offline: 'Offline',
      }.entries) {
        await tester.pumpWidget(
          MaterialApp(
            theme: theme,
            home: HomeScreen(
              connectionStatus: entry.key,
              onOpenFiles: () {},
              onOpenSettings: () {},
              onOpenRecentActivity: () {},
              onOpenConnectionDetails: () {},
              onSendClipboard: () {},
            ),
          ),
        );
        await tester.pump();
        expect(find.text(entry.value), findsOneWidget);
      }
    }
  });

  testWidgets('keeps setup recovery visible when paired', (tester) async {
    var setupOpened = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          setupBannerLabel: 'Notifications are off',
          onOpenSetup: () => setupOpened = true,
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Notifications are off'), findsOneWidget);
    await tester.tap(find.text('Notifications are off'));
    expect(setupOpened, isTrue);
  });

  testWidgets('renders live laptop telemetry when available', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch,
              batteryPercent: 88,
              batteryState: 'charging',
              cpuTemperatureCelsius: 65.4,
              memoryUsedBytes: 4 * 1073741824,
              memoryTotalBytes: 16 * 1073741824,
              storageUsedBytes: 250 * 1073741824,
              storageTotalBytes: 500 * 1073741824,
              cpuUsagePercent: 32.5,
            ),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Laptop telemetry'), findsOneWidget);
    expect(find.text('Readings look normal'), findsOneWidget);
    expect(find.text('Live from the laptop.'), findsOneWidget);
    expect(find.text('Laptop is running smoothly'), findsNothing);
    expect(find.text('Everything looks good.'), findsNothing);
    expect(find.text('88%'), findsOneWidget);
    expect(find.text('Charging'), findsOneWidget);
    expect(find.text('65.4°C'), findsOneWidget);
    expect(find.text('Normal'), findsOneWidget);
    expect(find.text('4.0 GB / 16.0 GB'), findsOneWidget);
    expect(find.text('25% used • 12.0 GB free'), findsOneWidget);
    expect(find.text('250.0 GB / 500.0 GB'), findsOneWidget);
    expect(find.text('50% used • 250.0 GB free'), findsOneWidget);
    expect(find.text('33%'), findsOneWidget);
    expect(find.text('Low'), findsOneWidget);
  });

  testWidgets('renders stale laptop telemetry as unavailable', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch - 15000,
              batteryPercent: 88,
              batteryState: 'charging',
              cpuTemperatureCelsius: 65.4,
            ),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Laptop telemetry'), findsOneWidget);
    expect(find.text('Telemetry unavailable'), findsOneWidget);
    expect(find.text('Waiting for a fresh reading.'), findsOneWidget);
    expect(find.text('Readings look normal'), findsNothing);
    expect(find.text('88%'), findsNothing);
    expect(find.text('Unavailable'), findsWidgets);
    expect(find.text('Laptop disconnected'), findsNothing);
  });

  testWidgets('uses two telemetry columns on a compact width', (tester) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch,
              batteryPercent: 88,
              batteryState: 'charging',
              cpuTemperatureCelsius: 65.4,
              memoryUsedBytes: 4 * 1073741824,
              memoryTotalBytes: 16 * 1073741824,
              storageUsedBytes: 250 * 1073741824,
              storageTotalBytes: 500 * 1073741824,
              cpuUsagePercent: 32.5,
            ),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CPU temperature'), findsOneWidget);
    expect(find.text('4.0 GB / 16.0 GB'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('places laptop telemetry above latest activity', (tester) async {
    tester.view.physicalSize = const Size(400, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch,
              batteryPercent: 88,
              batteryState: 'charging',
              cpuTemperatureCelsius: 65.4,
              memoryUsedBytes: 4 * 1073741824,
              memoryTotalBytes: 16 * 1073741824,
              storageUsedBytes: 250 * 1073741824,
              storageTotalBytes: 500 * 1073741824,
              cpuUsagePercent: 32.5,
            ),
          ),
          lastActivity: LastActivity(
            direction: ActivityDirection.received,
            summary: 'text (42 chars)',
            counterpart: 'laptop',
            timestamp: DateTime.now(),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Pinned deliberately: nothing asserted this order, which is how it was
    // reversed without a test failing.
    expect(
      tester.getTopLeft(find.text('Laptop telemetry')).dy,
      lessThan(tester.getTopLeft(find.text('Latest activity')).dy),
    );
  });

  testWidgets('splits the telemetry metrics into a two-up and a three-up row', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch,
              batteryPercent: 88,
              batteryState: 'charging',
              cpuTemperatureCelsius: 65.4,
              memoryUsedBytes: 4 * 1073741824,
              memoryTotalBytes: 16 * 1073741824,
              storageUsedBytes: 250 * 1073741824,
              storageTotalBytes: 500 * 1073741824,
              cpuUsagePercent: 32.5,
            ),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    Rect rectOf(String name) =>
        tester.getRect(find.byKey(Key('telemetry-$name')));
    double topOf(String name) => rectOf(name).top;
    double bottomOf(String name) => rectOf(name).bottom;

    // The two metrics that carry the most information lead, side by side.
    expect(topOf('memory'), topOf('storage'));
    expect(bottomOf('memory'), bottomOf('storage'));
    expect(rectOf('memory').width, rectOf('storage').width);

    // The three single-number metrics share the row beneath them.
    expect(topOf('battery'), topOf('temp'));
    expect(topOf('battery'), topOf('cpu'));
    expect(bottomOf('storage'), lessThan(topOf('battery')));

    // The bottom row is three across, so each tile is narrower than the two
    // above it. This is the assertion that catches a tile drifting back into
    // the crowded row it came from.
    expect(rectOf('cpu').width, lessThan(rectOf('memory').width));
    expect(rectOf('battery').width, rectOf('cpu').width);

    // Three across at 320dp is the narrowest width this ships at.
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'prefers disconnected over hot readings when the laptop is offline',
    (tester) async {
      tester.view.physicalSize = const Size(400, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: buildVidyutTheme(),
          home: HomeScreen(
            connectionStatus: ConnectionStatus.offline,
            laptopTelemetry: ValueNotifier(
              LaptopTelemetry(
                ts: DateTime.now().millisecondsSinceEpoch,
                cpuTemperatureCelsius: 90,
                cpuUsagePercent: 95,
              ),
            ),
            onOpenFiles: () {},
            onOpenSettings: () {},
            onOpenRecentActivity: () {},
            onOpenConnectionDetails: () {},
            onSendClipboard: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Laptop disconnected'), findsWidgets);
      expect(
        find.text('Telemetry pauses until it reconnects.'),
        findsOneWidget,
      );
      expect(find.text('CPU is too hot'), findsNothing);
      expect(find.text('Readings look normal'), findsNothing);
    },
  );

  testWidgets('reports a critical CPU temperature in the telemetry headline', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch,
              cpuTemperatureCelsius: 84.2,
              cpuUsagePercent: 91,
            ),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CPU is too hot'), findsOneWidget);
    expect(find.text('84.2°C. The laptop may slow down.'), findsOneWidget);
    expect(find.text('CPU is under load'), findsNothing);
    expect(find.text('Readings look normal'), findsNothing);
  });

  testWidgets('reports high CPU usage in the telemetry headline', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch,
              cpuTemperatureCelsius: 64,
              cpuUsagePercent: 88,
            ),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CPU is under load'), findsOneWidget);
    expect(find.text('88% in use.'), findsOneWidget);
    expect(find.text('Readings look normal'), findsNothing);
  });

  testWidgets('reports a warm CPU in the telemetry headline', (tester) async {
    tester.view.physicalSize = const Size(400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: buildVidyutTheme(),
        home: HomeScreen(
          connectionStatus: ConnectionStatus.connected,
          relayHealth: const RelayHealth(
            status: 'ok',
            relayName: 'Desk laptop',
            clipboardStatus: 'ok',
          ),
          laptopTelemetry: ValueNotifier(
            LaptopTelemetry(
              ts: DateTime.now().millisecondsSinceEpoch,
              cpuTemperatureCelsius: 73.1,
              cpuUsagePercent: 40,
            ),
          ),
          onOpenFiles: () {},
          onOpenSettings: () {},
          onOpenRecentActivity: () {},
          onOpenConnectionDetails: () {},
          onSendClipboard: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CPU is warm'), findsOneWidget);
    expect(find.text('73.1°C.'), findsOneWidget);
    expect(find.text('Readings look normal'), findsNothing);
  });
}
