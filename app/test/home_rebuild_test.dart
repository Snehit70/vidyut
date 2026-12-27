import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vidyut/main.dart';
import 'package:vidyut/src/activity/last_activity.dart';
import 'package:vidyut/src/activity/last_activity_repository.dart';
import 'package:vidyut/src/design/motion.dart';
import 'package:vidyut/src/foreground/foreground_service_client.dart';
import 'package:vidyut/src/pairing/pairing_code.dart';
import 'package:vidyut/src/pairing/pairing_repository.dart';
import 'package:vidyut/src/settings/app_settings_repository.dart';

/// Counts what the paired home screen rebuilds as the service reports in, and
/// checks what it shows once they have stopped.
void main() {
  setUp(() {
    Motion.loopsEnabled = false;
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() => Motion.loopsEnabled = true);

  Future<_Service> openHome(
    WidgetTester tester, {
    LastActivityRepository? activities,
    _Service? service,
  }) async {
    final storage = MemoryPairingStorage();
    await PairingRepository(storage).save(
      const PairingCode(host: '192.168.1.20', port: 17321, secret: 'secret'),
    );
    final client = service ?? _Service();
    await tester.pumpWidget(
      VidyutApp(
        appSettingsRepository: AppSettingsRepository(
          MemoryAppSettingsStorage(),
        ),
        lastActivityRepository:
            activities ?? LastActivityRepository(MemoryLastActivityStorage()),
        foregroundServiceClient: client,
        pairingRepository: PairingRepository(storage),
        relayConnectionFactory: (_) => throw UnimplementedError(),
      ),
    );
    await tester.pumpAndSettle();
    client
      ..emit({'kind': 'status', 'status': 'connected'})
      ..emit({
        'kind': 'health',
        'status': 'ok',
        'relayName': 'desk',
        'clipboardStatus': 'ok',
      });
    await tester.pumpAndSettle();
    return client;
  }

  Map<String, Object?> telemetry(int cpu) => {
    'kind': 'telemetry',
    'ts': DateTime.now().millisecondsSinceEpoch,
    'cpuUsagePercent': cpu,
  };

  testWidgets('a telemetry reading rebuilds only the telemetry section', (
    tester,
  ) async {
    final service = await openHome(tester);
    service.emit(telemetry(10));
    await tester.pumpAndSettle();
    expect(find.text('10%'), findsOneWidget);

    final rebuilt = await _rebuiltBy(() async {
      service.emit(telemetry(20));
      await tester.pump();
    });

    expect(find.text('20%'), findsOneWidget);
    expect(rebuilt, isNot(contains('HomeScreen')));
    expect(rebuilt, isNot(contains('_SyncStatusPanel')));
    expect(rebuilt, isNot(contains('_LatestActivitySection')));
  });

  testWidgets('an idle home rebuilds nothing, in front of someone or hidden', (
    tester,
  ) async {
    await openHome(tester);

    final idle = await _rebuiltBy(() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(seconds: 5));
      }
    });
    expect(idle, isEmpty);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    final hidden = await _rebuiltBy(
      () => tester.pump(const Duration(minutes: 5)),
    );
    expect(hidden, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('Ready'), findsOneWidget);
  });

  testWidgets('going offline clears the readings', (tester) async {
    final service = await openHome(tester);
    service.emit(telemetry(10));
    await tester.pumpAndSettle();
    expect(find.text('Laptop telemetry'), findsOneWidget);

    service.emit({'kind': 'status', 'status': 'offline'});
    await tester.pumpAndSettle();

    expect(find.text('Laptop telemetry'), findsNothing);
  });

  testWidgets('an open activity screen shows what the service writes', (
    tester,
  ) async {
    // The service has its own isolate, so its own repository on one store.
    final storage = MemoryLastActivityStorage();
    final service = await openHome(
      tester,
      activities: LastActivityRepository(storage),
    );
    await tester.tap(find.text('Latest activity'));
    await tester.pumpAndSettle();
    expect(find.text('No activity yet'), findsOneWidget);

    final received = LastActivity(
      direction: ActivityDirection.received,
      summary: 'text (5 chars)',
      counterpart: 'desk',
      timestamp: DateTime.now(),
      excerpt: 'hello',
    );
    await LastActivityRepository(storage).record(received);
    service.emit({'kind': 'activity', 'persisted': true, ...received.toJson()});
    await tester.pumpAndSettle();

    expect(find.text('“hello”'), findsOneWidget);
  });

  testWidgets('shows the last activity while a permission dialog is open', (
    tester,
  ) async {
    final activities = LastActivityRepository(MemoryLastActivityStorage());
    await activities.record(
      LastActivity(
        direction: ActivityDirection.sent,
        summary: 'image',
        counterpart: 'desk',
        timestamp: DateTime.now(),
      ),
    );
    final dialog = Completer<void>();
    await openHome(
      tester,
      activities: activities,
      service: _Service()..permissions = dialog.future,
    );

    expect(find.text('image to desk · just now'), findsOneWidget);
    dialog.complete();
    await tester.pumpAndSettle();
  });
}

Future<List<String>> _rebuiltBy(Future<void> Function() body) async {
  final rebuilt = <String>[];
  debugOnRebuildDirtyWidget = (element, _) =>
      rebuilt.add('${element.widget.runtimeType}');
  try {
    await body();
  } finally {
    debugOnRebuildDirtyWidget = null;
  }
  return rebuilt;
}

class _Service implements ForegroundServiceClient {
  final _callbacks = <TaskDataCallback>[];
  Future<void> permissions = Future.value();

  void emit(Map<String, Object?> data) {
    for (final callback in [..._callbacks]) {
      callback(data);
    }
  }

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> get isRunning async => false;

  @override
  Future<void> requestPermissions() => permissions;

  @override
  Future<void> start() async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> update() async {}

  @override
  void addTaskDataCallback(TaskDataCallback callback) =>
      _callbacks.add(callback);

  @override
  void removeTaskDataCallback(TaskDataCallback callback) =>
      _callbacks.remove(callback);

  @override
  Future<void> sendToTask(Object data) async {}
}
