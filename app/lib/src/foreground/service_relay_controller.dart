import 'dart:async';

import 'package:clipboard_autosend/clipboard_autosend.dart';
import 'package:flutter/services.dart';
import 'package:screenshot_observer/screenshot_observer.dart';
import 'package:vidyut_clipboard/vidyut_clipboard.dart';

import '../activity/last_activity.dart';
import '../pairing/pairing_code.dart';
import '../push/screenshot_push_controller.dart';
import '../push/verification_code.dart';
import '../receive/payload_receiver.dart';
import '../settings/app_settings.dart';
import '../settings/clipboard_pause.dart';
import '../share/link_payload.dart';
import '../share/share_payload.dart';
import '../share/share_publisher.dart';
import '../shared/relay_connection.dart';
import '../shared/format.dart';
import '../shared/wire.dart';
import '../transfer/phone_transfer_receiver.dart';

const serviceSyncCommand = {'kind': 'sync'};

/// Tells the service whether the UI is showing laptop telemetry.
Map<String, Object?> serviceTelemetryCommand({required bool active}) => {
  'kind': 'telemetry',
  'active': active,
};

/// Tells the service the phone's clipboard pause changed in storage.
const serviceClipboardPauseCommand = {'kind': 'clipboardPause'};

typedef ServicePairingLoader = Future<PairingCode?> Function();
typedef ServiceSettingsLoader = Future<AppSettings> Function();
typedef ServiceClipboardPauseLoader = Future<PhoneClipboardPause> Function();
typedef ServiceConnectionFactory =
    RelayConnection Function(PairingCode pairing);
typedef ServiceReceiverFactory = PayloadReceiver Function(AppSettings settings);
typedef ServiceTransferReceiverFactory =
    PhoneTransferReceiver Function(AppSettings settings);
typedef ServiceEmit = void Function(Map<String, Object?> message);
typedef ServiceRelayVerifiedRecorder = Future<void> Function(String secret);
typedef ServiceActivityRecorder = Future<void> Function(LastActivity activity);
typedef ServiceNotificationUpdate =
    Future<void> Function(String title, String text);

/// Publishes an auto-read clipboard payload through the one existing send path
/// (read-logs-auto-text D3): the manual `SharePublisher.publish`, so auto and
/// manual sends are indistinguishable on the wire.
typedef ServiceAutoSendPublish =
    Future<SharePublishResult> Function(SharePayload payload);

/// Reconnect delays after successive drops; stays at the last entry.
/// Capped at 32s (keepalive spec D4): steady-state drops are rare after the
/// MIUI toggles, so the cap only bounds screen-on staleness during outages.
const defaultReconnectBackoff = [
  Duration(seconds: 2),
  Duration(seconds: 4),
  Duration(seconds: 8),
  Duration(seconds: 16),
  Duration(seconds: 32),
];

/// Bounds each preparatory await in the sync pass (teardown, settings and
/// pairing loads, permission probes): after a process freeze a
/// platform-channel reply can be dropped outright, leaving a future that
/// never completes, and an unbounded await there wedges every later recovery
/// attempt (#35).
const defaultSyncStepTimeout = Duration(seconds: 10);

/// A sync pass still in flight after this long is presumed wedged on a
/// poisoned await; the watchdog abandons it and starts a fresh one (#35).
const defaultSyncStallTimeout = Duration(seconds: 45);

/// Cadence of the service-isolate watchdog — the last-resort recovery lever
/// for when every event-driven path (backoff timer, screen-on trigger, sync
/// command) has been lost to a freeze (#35). It only runs while there is
/// something to recover: not while connected, and not while unpaired.
const defaultWatchdogInterval = Duration(minutes: 1);

/// Owns the relay connection inside the foreground service isolate.
///
/// The UI never holds the receive socket: it observes `emit`ed messages
/// (`{'kind': 'status'}` / `{'kind': 'receive'}`) and asks for reconnection
/// by sending [serviceSyncCommand] to the task.
///
/// When the socket drops (WiFi loss, relay restart) the controller
/// reconnects on its own with [reconnectBackoff]; a successful connection
/// resets the backoff. The relay re-sends the current pool payload on every
/// auth, so the frame last handled is deduplicated across reconnects.
///
/// Sync passes are serialized and every await in them is bounded, and a
/// periodic watchdog abandons a stalled pass and revives a disconnected
/// controller whose timers were lost — a MIUI process freeze can drop a
/// platform-channel reply or a socket-death event, and without these guards
/// one poisoned future wedged reconnection permanently (#35).
class ServiceRelayController {
  ServiceRelayController({
    required this.loadPairing,
    required this.loadSettings,
    required this.connectionFactory,
    required this.receiverFactory,
    required this.emit,
    required this.updateNotification,
    this.activityRecorder,
    this.screenshotWatcher,
    this.pushController,
    this.screenOnEvents,
    this.networkAvailableEvents,
    this.clipboardAutoSendWatcher,
    this.autoSendPublish,
    this.transferReceiverFactory,
    this.markRelayVerified,
    this.loadClipboardPause,
    this.postedNotifications,
    VerificationCodeFilter? verificationCodes,
    this.deviceId = 'phone',
    this.reconnectBackoff = defaultReconnectBackoff,
    this.syncStepTimeout = defaultSyncStepTimeout,
    this.syncStallTimeout = defaultSyncStallTimeout,
    this.watchdogInterval = defaultWatchdogInterval,
  }) : _verificationCodes = verificationCodes ?? VerificationCodeFilter();

  final ServicePairingLoader loadPairing;
  final ServiceSettingsLoader loadSettings;
  final ServiceConnectionFactory connectionFactory;
  final ServiceReceiverFactory receiverFactory;
  final ServiceEmit emit;
  final ServiceNotificationUpdate updateNotification;
  final ServiceActivityRecorder? activityRecorder;

  /// Optional collaborator (injected like [connectionFactory] to keep this
  /// class testable). When present, [_sync] starts it while
  /// [AppSettings.autoPushScreenshots] is on and photo access is `full`, and
  /// pauses otherwise. Its lifetime spans reconnects — only [stop] tears it
  /// down. Screenshots it emits are the push pipeline's input (#28).
  final ScreenshotWatcher? screenshotWatcher;

  /// The auto-push pipeline (#28). Long-lived across reconnects: [_sync]
  /// re-attaches it to each fresh connection and [_teardown] detaches it, so
  /// its pending frame survives every connection swap (the offline hold).
  final ScreenshotPushController? pushController;

  /// Screen-on broadcasts from the native side (keepalive spec D5). An event
  /// while disconnected resets the backoff and reconnects immediately — the
  /// user who wakes the phone to screenshot must not wait out a 32s retry.
  /// A no-op while connected. Subscribed for the controller's whole lifetime;
  /// only [stop] cancels it.
  final Stream<void>? screenOnEvents;

  /// An event each time the phone has a usable network again, such as Wi-Fi
  /// coming back. Like [screenOnEvents], an event while disconnected resets
  /// the backoff and reconnects now instead of after up to 32s.
  final Stream<void>? networkAvailableEvents;

  /// Opt-in READ_LOGS auto-text watcher (read-logs-auto-text D2). When present,
  /// [_sync] starts it while [AppSettings.enableClipboardAutoSend] is on **and**
  /// `READ_LOGS` is granted, and stops it otherwise. Its lifetime spans
  /// reconnects — only [stop] tears it down. Reads it emits are echo-guarded
  /// (D4) and published through [autoSendPublish] (D3).
  final ClipboardAutoSendWatcher? clipboardAutoSendWatcher;

  /// The one publish path for auto-read text (D3). Left null when the auto-send
  /// watcher is absent (tests, no plugin).
  final ServiceAutoSendPublish? autoSendPublish;
  final ServiceTransferReceiverFactory? transferReceiverFactory;

  /// Pins a pairing whose laptop proved it holds the secret, so later
  /// sessions refuse a relay that cannot (ADR 0023).
  final ServiceRelayVerifiedRecorder? markRelayVerified;

  /// Reads the phone's clipboard pause on every [_sync] and on
  /// [serviceClipboardPauseCommand]. Absent means never paused.
  final ServiceClipboardPauseLoader? loadClipboardPause;

  /// Other apps' notifications, listened to while
  /// [AppSettings.forwardVerificationCodes] is on and notification access is
  /// granted. Codes found in them go out through [autoSendPublish].
  final PostedNotifications? postedNotifications;
  final VerificationCodeFilter _verificationCodes;

  final String deviceId;
  final List<Duration> reconnectBackoff;
  final Duration syncStepTimeout;
  final Duration syncStallTimeout;
  final Duration watchdogInterval;

  RelayConnection? _connection;
  // Whether the UI is showing laptop telemetry; carried across reconnects.
  bool _telemetryWanted = false;
  PhoneTransferReceiver? _transferReceiver;
  PayloadReceiveController? _receiveController;
  StreamSubscription<ConnectionStatus>? _statusSubscription;
  StreamSubscription<RelayEvent>? _eventSubscription;
  StreamSubscription<RelayHealth>? _healthSubscription;
  StreamSubscription<LaptopTelemetry>? _telemetrySubscription;
  StreamSubscription<ScreenshotEvent>? _screenshotEventsSubscription;
  StreamSubscription<String>? _screenshotDiagnosticsSubscription;
  StreamSubscription<void>? _screenOnSubscription;
  StreamSubscription<void>? _networkAvailableSubscription;
  StreamSubscription<ManualClipboardReadResult>? _manualReadSubscription;
  StreamSubscription<String>? _autoSendTextsSubscription;
  StreamSubscription<String>? _autoSendDiagnosticsSubscription;
  StreamSubscription<PostedNotification>? _postedNotificationsSubscription;
  bool _verificationCodesInertLogged = false;
  ConnectionStatus _lastStatus = ConnectionStatus.offline;
  bool _screenshotWatching = false;
  bool _screenshotPaused = false;
  bool _autoSendWatching = false;
  bool _autoSendInertLogged = false;
  bool _manualSendInFlight = false;
  PhoneClipboardPause _clipboardPause = const PhoneClipboardPause.off();
  Timer? _clipboardPauseTimer;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  bool _stopped = false;
  Timer? _watchdogTimer;
  bool _syncing = false;
  bool _resyncRequested = false;
  DateTime? _syncStartedAt;

  /// When the current connection attempt started, for telling one still
  /// waiting on the laptop from one whose outcome was lost.
  DateTime? _connectStartedAt;
  int _syncGeneration = 0;

  /// The last sync pass found no stored pairing. Unpaired-offline is a
  /// deliberate resting state (recovery is the UI's sync command after a
  /// save), so the watchdog must not churn syncs — and flood the debug log —
  /// against it.
  bool _unpaired = false;

  /// Nonce of the newest laptop frame taken in. It outlives each connection:
  /// it drops the relay's re-send after a reconnect, and it tells a slow
  /// receive that a newer copy has arrived.
  String? _lastHandledNonce;

  /// What the notification last showed, or was asked to.
  (String, String)? _notification;

  /// The exact text last written to the clipboard on behalf of a received
  /// payload (D4). An auto-read equal to it is dropped before publish, then the
  /// record is cleared so a genuine re-copy of the same text still sends.
  String? _lastReceivedClipboardWrite;
  String? _lastRelayName;
  String? _pairingName;

  /// Hostname from the last health frame, else the pairing name, else laptop.
  String get knownCounterpart =>
      activityCounterpart(_lastRelayName ?? _pairingName);

  Future<void> start() {
    _screenOnSubscription ??= screenOnEvents?.listen((_) => _onScreenOn());
    _networkAvailableSubscription ??= networkAvailableEvents?.listen(
      (_) => _onNetworkAvailable(),
    );
    _manualReadSubscription ??= clipboardAutoSendWatcher?.manualResults.listen(
      (result) => unawaited(_onManualClipboardResult(result)),
    );
    return _sync();
  }

  void _armWatchdog() {
    if (_stopped) return;
    _watchdogTimer ??= Timer.periodic(watchdogInterval, (_) => _watchdogTick());
  }

  /// Screen-on trigger (keepalive spec D5): reconnect immediately if not
  /// connected, no-op when connected. The debug-log line is the phone-side
  /// timestamp for the ≤2s screen-on → auth_ok measurement (E2E §11).
  void _onScreenOn() {
    if (_stopped) return;
    _abandonStalledSync();
    if (_lastStatus == ConnectionStatus.connected) return;
    _log('Screen on while disconnected; reconnecting now.');
    _reconnectAttempt = 0;
    unawaited(_sync());
  }

  /// Network-back trigger: like [_onScreenOn], but only while offline, and a
  /// pass already in flight is left to finish. Android reports the current
  /// network on subscribe, which would otherwise start a second connection
  /// beside the first one still waiting for auth_ok.
  void _onNetworkAvailable() {
    if (_stopped) return;
    _abandonStalledSync();
    if (_lastStatus != ConnectionStatus.offline) return;
    _reconnectAttempt = 0;
    if (_syncing) return;
    _log('Network back while disconnected; reconnecting now.');
    unawaited(_sync());
  }

  void _watchdogTick() {
    if (_stopped) return;
    if (_abandonStalledSync()) {
      _reconnectAttempt = 0;
      unawaited(_sync());
      return;
    }
    if (_syncing) return;
    if (_lastStatus == ConnectionStatus.connected || _unpaired) {
      // Nothing to recover. The next sync pass or lost connection arms it
      // again, so an idle connected phone is not woken every minute.
      _watchdogTimer?.cancel();
      _watchdogTimer = null;
      return;
    }
    // An attempt still inside its connect timeout is not lost. Restarting it
    // would also reset the backoff, so an absent laptop was retried at 2s
    // over and over instead of every 32s.
    final connectStartedAt = _connectStartedAt;
    if (_lastStatus == ConnectionStatus.searching &&
        connectStartedAt != null &&
        DateTime.now().difference(connectStartedAt) <= syncStallTimeout) {
      return;
    }
    if (_reconnectTimer == null) {
      // Disconnected with nothing scheduled to fix it: every event-driven
      // recovery path has been lost (e.g. a socket-death event dropped
      // during a freeze).
      _log(
        'Watchdog: disconnected with no pending reconnect; reconnecting now.',
      );
      _reconnectAttempt = 0;
      unawaited(_sync());
    }
  }

  /// Retires a sync pass that has been in flight past [syncStallTimeout], so
  /// its late completions become no-ops and a fresh pass can take over.
  /// Returns whether a pass was abandoned.
  bool _abandonStalledSync() {
    final startedAt = _syncStartedAt;
    if (startedAt == null ||
        DateTime.now().difference(startedAt) <= syncStallTimeout) {
      return false;
    }
    _log(
      'Watchdog: sync stalled; abandoning it and reconnecting.',
      isError: true,
    );
    _syncGeneration += 1;
    _syncing = false;
    _syncStartedAt = null;
    return true;
  }

  Future<void> _recordRelayVerified(String secret) async {
    final record = markRelayVerified;
    if (record == null) return;
    try {
      await record(secret);
    } on Object catch (error) {
      // Unpinned, the next session still verifies a relay that offers a
      // proof; it just cannot yet refuse one that does not.
      _log('Could not record the verified laptop: $error', isError: true);
    }
  }

  Future<void> handleTaskData(Object? data) async {
    if (data is! Map) return;
    switch (data['kind']) {
      case 'sync':
        _reconnectAttempt = 0;
        await _sync();
        return;
      case 'telemetry':
        _telemetryWanted = data['active'] == true;
        _connection?.telemetryWanted = _telemetryWanted;
        return;
      case 'clipboardPause':
        await _reloadClipboardPause();
        return;
    }
  }

  bool get _clipboardPaused => _clipboardPause.activeAt(DateTime.now());

  Future<void> _reloadClipboardPause() async {
    final load = loadClipboardPause;
    if (load == null) return;
    final PhoneClipboardPause pause;
    try {
      pause = await _bounded(load(), 'load clipboard pause');
    } on Object catch (error) {
      _log('Could not read the clipboard pause: $error', isError: true);
      return;
    }
    if (_stopped) return;
    final wasPaused = _clipboardPaused;
    _clipboardPause = pause;
    _clipboardPauseTimer?.cancel();
    _clipboardPauseTimer = null;
    final until = pause.until;
    if (pause.paused && until != null) {
      final remaining = until.difference(DateTime.now());
      if (remaining > Duration.zero) {
        _clipboardPauseTimer = Timer(remaining, _onClipboardPauseExpired);
      }
    }
    if (_clipboardPaused == wasPaused) return;
    if (_clipboardPaused) {
      // A screenshot held for the next connect must not go out mid-pause.
      pushController?.clearPending(reason: 'Clipboard sync paused');
    }
    _log(
      _clipboardPaused ? 'Clipboard sync paused.' : 'Clipboard sync resumed.',
    );
    _emitClipboardPause();
    final (title, text) = _notificationCopy(_lastStatus);
    await _notify(title, text, 'clipboard pause');
  }

  void _onClipboardPauseExpired() {
    _clipboardPauseTimer = null;
    if (_stopped) return;
    _clipboardPause = const PhoneClipboardPause.off();
    _log('Clipboard sync resumed: the pause ran out.');
    _emitClipboardPause();
    unawaited(_publishStatus(_lastStatus));
  }

  void _emitClipboardPause() {
    emit({
      'kind': 'clipboardPause',
      'pause': _clipboardPaused ? _clipboardPause.encode() : '',
    });
  }

  Future<void> _onManualClipboardResult(
    ManualClipboardReadResult result,
  ) async {
    if (_stopped) return;
    final publish = autoSendPublish;
    if (publish == null) {
      await _notify(
        'Vidyut could not send',
        'Clipboard publisher is unavailable.',
        'manual send: no publisher',
      );
      return;
    }
    switch (result.status) {
      case ManualClipboardReadStatus.empty:
        _log('Manual clipboard send stopped: clipboard is empty.');
        await _notify(
          'Vidyut could not send',
          'The clipboard has no text.',
          'manual send: empty clipboard',
        );
        return;
      case ManualClipboardReadStatus.unreadable:
        _log('Manual clipboard read failed.', isError: true);
        await _notify(
          'Vidyut could not send',
          'Clipboard text could not be read.',
          'manual send: unreadable',
        );
        return;
      case ManualClipboardReadStatus.focusTimeout:
        _log('Manual clipboard read timed out.', isError: true);
        await _notify(
          'Vidyut could not send',
          'Clipboard access timed out. Tap to try again.',
          'manual send: native focus timeout',
        );
        return;
      case ManualClipboardReadStatus.busy:
        _log('Manual clipboard send ignored: another read is active.');
        await _notify(
          'Vidyut is already sending',
          'Wait for the current send to finish.',
          'manual send: native busy',
        );
        return;
      case ManualClipboardReadStatus.text:
        break;
    }
    if (_manualSendInFlight) {
      _log('Manual clipboard send ignored: publish already in progress.');
      await _notify(
        'Vidyut is already sending',
        'Wait for the current send to finish.',
        'manual send: already in flight',
      );
      return;
    }
    final text = result.text;
    if (text == null || text.trim().isEmpty) {
      _log('Manual clipboard result had no text.', isError: true);
      await _notify(
        'Vidyut could not send',
        'Clipboard text could not be read.',
        'manual send: empty result',
      );
      return;
    }
    _manualSendInFlight = true;
    // A URL is published as a link, so the laptop both holds it in the
    // clipboard and opens it. The clipboard half is what makes this worth doing
    // even when the tab is closed again.
    final payload = looksLikeUrl(text)
        ? SharePayload.link(text.trim())
        : SharePayload.text(text);
    try {
      final publishResult = await publish(payload);
      _log(
        'Manual clipboard send: ${publishResult.message}',
        isError: !publishResult.published,
      );
      unawaited(
        recordActivity(
          _sentTextActivity(
            text,
            publishResult.published
                ? ActivityOutcome.completed
                : ActivityOutcome.failed,
          ),
        ),
      );
      await _notify(
        publishResult.published
            ? 'Vidyut sent to laptop'
            : 'Vidyut could not send',
        publishResult.published
            ? payload.type == SharePayloadType.link
                  ? 'Copied link sent.'
                  : 'Copied text sent.'
            : publishResult.message,
        'manual send: result',
      );
      emit({
        'kind': 'send',
        'sent': publishResult.published,
        'message': publishResult.message,
        'type': payload.type == SharePayloadType.link ? 'link' : 'text',
        'size': text.length,
      });
    } catch (error) {
      _log('Manual clipboard send failed: $error', isError: true);
      unawaited(
        recordActivity(_sentTextActivity(text, ActivityOutcome.failed)),
      );
      await _notify(
        'Vidyut could not send',
        'Tap to try again.',
        'manual send: threw',
      );
    } finally {
      _manualSendInFlight = false;
    }
  }

  Future<void> stop() async {
    _stopped = true;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _clipboardPauseTimer?.cancel();
    _clipboardPauseTimer = null;
    await _screenOnSubscription?.cancel();
    _screenOnSubscription = null;
    await _networkAvailableSubscription?.cancel();
    _networkAvailableSubscription = null;
    await _manualReadSubscription?.cancel();
    _manualReadSubscription = null;
    await _stopScreenshotWatcher();
    await _stopClipboardAutoSendWatcher();
    await _stopVerificationCodes();
    await _teardown();
  }

  /// Records the text just written to the clipboard for a received payload, so
  /// the echo guard (D4) can drop the auto-read it provokes. Called from the
  /// composition's receive-clipboard wrapper after a successful write.
  void recordReceivedClipboardText(String text) {
    _lastReceivedClipboardWrite = text;
  }

  /// Persists a meaningful outcome in the service isolate before notifying the
  /// UI. This keeps activity durable even when the app surface is not open.
  Future<void> recordActivity(LastActivity activity) async {
    var persisted = false;
    try {
      await activityRecorder?.call(activity);
      persisted = activityRecorder != null;
    } catch (error, stackTrace) {
      _log('Activity persistence failed: $error\n$stackTrace', isError: true);
    }
    emit({'kind': 'activity', ...activity.toJson(), 'persisted': persisted});
  }

  Future<void> _sync() async {
    if (_stopped) return;
    _armWatchdog();
    if (_syncing) {
      // A pass is already in flight; run another when it finishes so a
      // just-changed setting or pairing is never missed.
      _resyncRequested = true;
      return;
    }
    _syncing = true;
    _syncStartedAt = DateTime.now();
    final generation = ++_syncGeneration;
    try {
      await _syncOnce(generation);
    } on Object catch (error) {
      if (_retired(generation)) return;
      _log(
        error is TimeoutException
            ? 'Sync step timed out (${error.message}); retrying.'
            : 'Sync failed: $error; retrying.',
        isError: true,
      );
      // The pass already closed the previous connection. Left at "connected",
      // the status would keep every recovery path from acting.
      unawaited(_publishStatus(ConnectionStatus.offline));
      _scheduleReconnect();
    } finally {
      // An abandoned pass (generation retired by the watchdog) must not
      // clear state the fresh pass now owns.
      if (generation == _syncGeneration) {
        _syncing = false;
        _syncStartedAt = null;
        if (_resyncRequested) {
          _resyncRequested = false;
          unawaited(_sync());
        }
      }
    }
  }

  /// Whether a sync pass has lost its right to act: the service stopped, or
  /// the watchdog gave its place to a newer pass.
  bool _retired(int generation) => _stopped || generation != _syncGeneration;

  /// Bounds a preparatory await in [_syncOnce]; see [syncStepTimeout].
  Future<T> _bounded<T>(Future<T> step, String label) {
    return step.timeout(
      syncStepTimeout,
      onTimeout: () => throw TimeoutException(label, syncStepTimeout),
    );
  }

  /// Shows a notification without ever letting the caller wait forever.
  ///
  /// The same dropped platform-channel reply that [_bounded] exists for also
  /// strands the manual-send path: an unbounded await there sits inside the
  /// `_manualSendInFlight` guard, so the `finally` that releases it never runs
  /// and every later tap is refused as "already sending" for the life of the
  /// process. A timed-out notification is cosmetic, so the timeout is logged
  /// and swallowed rather than thrown, which also keeps it from escaping into
  /// the unawaited manual-result listener.
  ///
  /// Text already showing is left alone: every update is two platform calls
  /// and a re-post by the system.
  Future<void> _notify(String title, String text, String label) async {
    if (_notification == (title, text)) return;
    _notification = (title, text);
    try {
      await _bounded(updateNotification(title, text), label);
    } on TimeoutException {
      _notification = null;
      _log('Notification update timed out: $label', isError: true);
    } on Object catch (error) {
      _notification = null;
      _log('Notification update failed: $label: $error', isError: true);
    }
  }

  Future<void> _syncOnce(int generation) async {
    await _bounded(_teardown(), 'teardown');
    // The observer's lifetime tracks the setting and photo grant, not the relay
    // connection (§6: always-on while the service runs), so reconcile it before
    // the pairing check — it must keep watching even while unpaired/offline.
    final settings = await _bounded(loadSettings(), 'load settings');
    if (_retired(generation)) return;
    await _reloadClipboardPause();
    if (_retired(generation)) return;
    await _bounded(_reconcileScreenshotWatcher(settings), 'screenshot watcher');
    if (_retired(generation)) return;
    await _bounded(
      _reconcileClipboardAutoSendWatcher(settings),
      'auto-send watcher',
    );
    if (_retired(generation)) return;
    await _bounded(_reconcileVerificationCodes(settings), 'verification codes');
    if (_retired(generation)) return;
    final pairing = await _bounded(loadPairing(), 'load pairing');
    if (_retired(generation)) return;
    _unpaired = pairing == null;
    _pairingName = pairing?.name;
    if (_unpaired) _lastRelayName = null;
    if (pairing == null) {
      _log('No pairing stored; staying offline.');
      await _bounded(
        _publishStatus(ConnectionStatus.offline),
        'publish status',
      );
      return;
    }
    _log('Connecting to relay at ${pairing.host}:${pairing.port}.');
    final connection = connectionFactory(pairing);
    connection.telemetryWanted = _telemetryWanted;
    _connection = connection;
    // Attach before start() so the pipeline sees this session's `connected`
    // transition and republishes any frame held while offline.
    pushController?.attachSession(connection, pairingSecret: pairing.secret);
    ConnectionStatus? seen;
    _statusSubscription = connection.status.listen((status) {
      // A failed connect reports offline twice: the error, then the close.
      if (status == seen) return;
      seen = status;
      if (status == ConnectionStatus.connected) {
        _reconnectAttempt = 0;
        if (connection.relayVerified && !pairing.relayVerified) {
          unawaited(_recordRelayVerified(pairing.secret));
        }
      }
      if (status == ConnectionStatus.offline) {
        _scheduleReconnect();
      }
      unawaited(_publishStatus(status));
    });
    _eventSubscription = connection.events.listen((event) {
      _log(event.message, isError: event.isError);
    });
    _healthSubscription = connection.health.listen((health) {
      final relayName = health.relayName.trim();
      _lastRelayName = relayName.isEmpty ? null : relayName;
      emit({
        'kind': 'health',
        'status': health.status,
        'relayName': health.relayName,
        'clipboardStatus': health.clipboardStatus,
        'clipboardError': health.clipboardError,
        'clipboardPaused': health.clipboardPaused,
        'clipboardPausedUntilMs':
            health.clipboardPausedUntil?.millisecondsSinceEpoch,
      });
      if (health.degraded) {
        _log(
          'Laptop clipboard needs attention: '
          '${health.clipboardError ?? health.clipboardStatus ?? 'degraded'}.',
          isError: true,
        );
      }
    });
    _telemetrySubscription = connection.telemetry.listen((telemetry) {
      emit({'kind': 'telemetry', ...telemetry.toJson()});
    });
    _receiveController = PayloadReceiveController(
      frames: connection.payloads.where(_shouldHandleFrame),
      pairingSecret: pairing.secret,
      receiver: receiverFactory(settings),
      isSuperseded: (frame) => frame.nonce != _lastHandledNonce,
      onResult: (frame, result) =>
          unawaited(_handleReceiveResult(frame, result)),
    )..start();
    _transferReceiver = transferReceiverFactory?.call(settings);
    _transferReceiver?.start(connection, pairing);
    _connectStartedAt = DateTime.now();
    await connection.start();
  }

  Future<void> _handleReceiveResult(
    PayloadFrame frame,
    PayloadReceiveResult result,
  ) async {
    final type = frame.type.wireName;
    final size = _payloadSizeBytes(frame.payload);
    final counterpart = _counterpartForOrigin(frame.origin);
    final detail = result.byteSize == null
        ? null
        : formatMediaDetail(
            bytes: result.byteSize!,
            mime: result.mime,
            width: result.width,
            height: result.height,
          );
    await recordActivity(
      LastActivity(
        direction: ActivityDirection.received,
        summary: '$type (${formatBytes(size)})',
        counterpart: counterpart,
        timestamp: DateTime.now(),
        payloadId: frame.nonce,
        outcome: result.received
            ? ActivityOutcome.completed
            : ActivityOutcome.failed,
        excerpt: result.excerpt,
        previewPath: result.imagePath,
        detail: detail,
      ),
    );
    emit({
      'kind': 'receive',
      'received': result.received,
      'message': result.message,
      'type': type,
      'size': size,
      'origin': counterpart,
      'payloadId': frame.nonce,
      'activityHandled': true,
      if (result.excerpt != null) 'excerpt': result.excerpt,
      if (result.imagePath != null) 'previewPath': result.imagePath,
      if (result.mime != null) 'mime': result.mime,
      if (result.byteSize != null) 'byteSize': result.byteSize,
      if (result.width != null) 'width': result.width,
      if (result.height != null) 'height': result.height,
    });
  }

  /// Drops the phone's own frames and the pool re-send that follows every
  /// reconnect: the relay pushes its current payload, unchanged, after each
  /// auth, so a frame with the same nonce has already been handled.
  bool _shouldHandleFrame(PayloadFrame frame) {
    if (frame.origin == deviceId) return false;
    if (frame.nonce == _lastHandledNonce) return false;
    _lastHandledNonce = frame.nonce;
    // Recorded as handled first, so the pool re-send after a reconnect does
    // not bring a copy made during the pause back once it lifts.
    if (_clipboardPaused) {
      _log('Clipboard sync paused: left a laptop copy off this phone.');
      return false;
    }
    return true;
  }

  /// Brings the observer in line with the current settings and photo grant.
  /// Idempotent and safe to call on every [_sync] (including reconnects): a
  /// watcher already in the right state is left untouched, so the native
  /// observer isn't churned — and its start watermark isn't reset — on a
  /// reconnect.
  Future<void> _reconcileScreenshotWatcher(AppSettings settings) async {
    final watcher = screenshotWatcher;
    if (watcher == null) return;

    if (!settings.autoPushScreenshots) {
      await _stopScreenshotWatcher();
      // Toggle off clears the hold too (§7): a held frame must not surface
      // minutes later when the user has said stop.
      pushController?.clearPending();
      _setScreenshotPaused(false);
      return;
    }

    final access = await watcher.accessLevel();
    if (access == ScreenshotAccessLevel.full) {
      await _startScreenshotWatcher(watcher);
    } else {
      // Setting on but access isn't full: the observer can't work (§5). Stop it
      // and surface the paused state; recovery is a Settings deep-link in the UI.
      await _stopScreenshotWatcher();
      _setScreenshotPaused(true, access: access);
    }
  }

  Future<void> _startScreenshotWatcher(ScreenshotWatcher watcher) async {
    if (_screenshotWatching) {
      _setScreenshotPaused(false);
      return;
    }
    _screenshotEventsSubscription = watcher.events.listen(_onScreenshotEvent);
    _screenshotDiagnosticsSubscription = watcher.diagnostics.listen(_log);
    try {
      await watcher.start();
      _screenshotWatching = true;
      _setScreenshotPaused(false);
      _log('Screenshot observer started.');
    } on PlatformException catch (error) {
      // Access downgraded between the check and start(); treat as paused.
      await _cancelScreenshotSubscriptions();
      _log(
        'Screenshot observer refused to start: ${error.code} '
        '(${error.message}).',
        isError: true,
      );
      _setScreenshotPaused(true);
    }
  }

  Future<void> _stopScreenshotWatcher() async {
    await _cancelScreenshotSubscriptions();
    if (!_screenshotWatching) return;
    _screenshotWatching = false;
    try {
      await screenshotWatcher?.stop();
    } catch (error) {
      _log('Screenshot observer stop failed: $error', isError: true);
    }
    _log('Screenshot observer stopped.');
  }

  Future<void> _cancelScreenshotSubscriptions() async {
    await _screenshotEventsSubscription?.cancel();
    _screenshotEventsSubscription = null;
    await _screenshotDiagnosticsSubscription?.cancel();
    _screenshotDiagnosticsSubscription = null;
  }

  /// Logs the "event emitted" stage (§7) — the observer spec's scope ends at a
  /// screenshot delivered to this isolate — then hands the event to the push
  /// pipeline (#28).
  void _onScreenshotEvent(ScreenshotEvent event) {
    _log(
      'Screenshot emitted: id=${event.id} name=${event.displayName} '
      'size=${event.sizeBytes} detectedAt=${event.detectedAtEpochMillis}',
    );
    if (_clipboardPaused) {
      _log('Clipboard sync paused: screenshot not sent.');
      return;
    }
    pushController?.handleEvent(event);
  }

  /// Brings the auto-send watcher in line with the setting and the READ_LOGS
  /// grant (D2/D-Degrade). Idempotent and safe on every [_sync]: a watcher
  /// already in the right state is untouched, so reconnects don't churn the
  /// logcat subprocess. The watcher stays inert (never spawned) unless both the
  /// setting is on and the grant is present.
  Future<void> _reconcileClipboardAutoSendWatcher(AppSettings settings) async {
    final watcher = clipboardAutoSendWatcher;
    if (watcher == null) return;

    if (!settings.enableClipboardAutoSend) {
      await _stopClipboardAutoSendWatcher();
      _autoSendInertLogged = false;
      return;
    }

    final granted = await watcher.hasReadLogsPermission();
    if (granted) {
      await _startClipboardAutoSendWatcher(watcher);
    } else {
      // Setting on but READ_LOGS absent: the watcher would be inert (logcat
      // sees no system tag), so don't spawn it. The advanced screen's grant
      // line is the single source of truth; log once, not on every reconnect.
      await _stopClipboardAutoSendWatcher();
      if (!_autoSendInertLogged) {
        _autoSendInertLogged = true;
        _log(
          'Clipboard auto-send enabled but READ_LOGS not granted; watcher '
          'inert. Run the adb setup in Advanced.',
        );
      }
    }
  }

  Future<void> _startClipboardAutoSendWatcher(
    ClipboardAutoSendWatcher watcher,
  ) async {
    _autoSendInertLogged = false;
    if (_autoSendWatching) return;
    _autoSendTextsSubscription = watcher.texts.listen(_onAutoReadText);
    _autoSendDiagnosticsSubscription = watcher.diagnostics.listen(_log);
    try {
      await watcher.start();
      _autoSendWatching = true;
    } on PlatformException catch (error) {
      await _cancelAutoSendSubscriptions();
      _log(
        'Clipboard auto-send watcher refused to start: ${error.code} '
        '(${error.message}).',
        isError: true,
      );
    }
  }

  Future<void> _stopClipboardAutoSendWatcher() async {
    await _cancelAutoSendSubscriptions();
    if (!_autoSendWatching) return;
    _autoSendWatching = false;
    try {
      await clipboardAutoSendWatcher?.stop();
    } catch (error) {
      _log('Clipboard auto-send watcher stop failed: $error', isError: true);
    }
  }

  Future<void> _cancelAutoSendSubscriptions() async {
    await _autoSendTextsSubscription?.cancel();
    _autoSendTextsSubscription = null;
    await _autoSendDiagnosticsSubscription?.cancel();
    _autoSendDiagnosticsSubscription = null;
  }

  /// An auto-read arrived. Drop it if it echoes the last received-payload write
  /// (D4), otherwise publish it through the one existing send path (D3).
  Future<void> _onAutoReadText(String text) async {
    if (text == _lastReceivedClipboardWrite) {
      // Consume the record so a deliberate re-copy of the same text still sends.
      _lastReceivedClipboardWrite = null;
      _log(
        'Clipboard auto-send: echo guard dropped a received-payload re-read.',
      );
      return;
    }
    if (_clipboardPaused) {
      _log('Clipboard sync paused: auto-read text not sent.');
      return;
    }
    final publish = autoSendPublish;
    if (publish == null) return;
    _log('Clipboard auto-send: forwarding ${text.length} chars to publish.');
    try {
      final result = await publish(SharePayload.text(text));
      _log(
        'Clipboard auto-send publish: ${result.message}',
        isError: !result.published,
      );
      unawaited(
        recordActivity(
          _sentTextActivity(
            text,
            result.published
                ? ActivityOutcome.completed
                : ActivityOutcome.failed,
          ),
        ),
      );
    } catch (error) {
      _log('Clipboard auto-send publish failed: $error', isError: true);
      unawaited(
        recordActivity(_sentTextActivity(text, ActivityOutcome.failed)),
      );
    }
  }

  /// Listens to notifications only while the setting is on and access is
  /// granted. Like the auto-send watcher, the subscription spans reconnects.
  Future<void> _reconcileVerificationCodes(AppSettings settings) async {
    final notifications = postedNotifications;
    if (notifications == null) return;
    if (!settings.forwardVerificationCodes) {
      await _stopVerificationCodes();
      _verificationCodesInertLogged = false;
      return;
    }
    if (!await notifications.hasAccess()) {
      await _stopVerificationCodes();
      if (!_verificationCodesInertLogged) {
        _verificationCodesInertLogged = true;
        _log(
          'Verification codes enabled but notification access is off; '
          'allow it in Settings.',
        );
      }
      return;
    }
    _verificationCodesInertLogged = false;
    _postedNotificationsSubscription ??= notifications.notifications.listen(
      (notification) => unawaited(_onPostedNotification(notification)),
      onError: (Object error) =>
          _log('Notification listener failed: $error', isError: true),
    );
  }

  Future<void> _stopVerificationCodes() async {
    await _postedNotificationsSubscription?.cancel();
    _postedNotificationsSubscription = null;
  }

  /// Sends the code in [notification], if it has one. The code itself never
  /// reaches the log or Activity; only the app it came from does.
  Future<void> _onPostedNotification(PostedNotification notification) async {
    final code = _verificationCodes.codeFor(notification);
    if (code == null) return;
    if (_clipboardPaused) {
      _log('Clipboard sync paused: verification code not sent.');
      return;
    }
    final publish = autoSendPublish;
    if (publish == null) return;
    var outcome = ActivityOutcome.failed;
    try {
      final result = await publish(SharePayload.text(code));
      if (result.published) outcome = ActivityOutcome.completed;
      _log(
        result.published
            ? 'Verification code from ${notification.packageName} sent.'
            : 'Verification code from ${notification.packageName} not sent: '
                  '${result.message}',
        isError: !result.published,
      );
    } catch (error) {
      _log('Verification code publish failed: $error', isError: true);
    }
    unawaited(
      recordActivity(
        LastActivity(
          direction: ActivityDirection.sent,
          summary: 'verification code',
          counterpart: knownCounterpart,
          timestamp: DateTime.now(),
          outcome: outcome,
        ),
      ),
    );
  }

  void _setScreenshotPaused(bool paused, {ScreenshotAccessLevel? access}) {
    if (_screenshotPaused == paused) return;
    _screenshotPaused = paused;
    emit({'kind': 'screenshotAccess', 'paused': paused, 'level': access?.name});
    if (paused) {
      _log(
        'Auto-send screenshots paused — allow all photos '
        '(access: ${access?.name ?? 'unknown'}).',
        isError: true,
      );
    }
  }

  void _scheduleReconnect() {
    if (_stopped) return;
    // Off while connected, and a freeze can drop the timer below.
    _armWatchdog();
    if (_reconnectTimer != null) return;
    final delay = reconnectBackoff.isEmpty
        ? Duration.zero
        : reconnectBackoff[_reconnectAttempt.clamp(
            0,
            reconnectBackoff.length - 1,
          )];
    _reconnectAttempt += 1;
    _log(
      'Connection lost; retrying in ${delay.inSeconds}s '
      '(attempt $_reconnectAttempt).',
    );
    _reconnectTimer = Timer(delay, () {
      _reconnectTimer = null;
      if (_stopped) return;
      unawaited(_sync());
    });
  }

  Future<void> _teardown() async {
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    pushController?.detachSession();
    // Taken before the first await: a teardown that outlives its time limit
    // finishes in the background, when these fields may already belong to the
    // next session.
    final subscriptions = <StreamSubscription<Object?>?>[
      _statusSubscription,
      _eventSubscription,
      _healthSubscription,
      _telemetrySubscription,
    ];
    final receiveController = _receiveController;
    final transferReceiver = _transferReceiver;
    final connection = _connection;
    _statusSubscription = null;
    _eventSubscription = null;
    _healthSubscription = null;
    _telemetrySubscription = null;
    _receiveController = null;
    _transferReceiver = null;
    _connection = null;
    _connectStartedAt = null;
    for (final subscription in subscriptions) {
      await subscription?.cancel();
    }
    await receiveController?.dispose();
    // Together, so a receiver slow to stop cannot leave the old socket open
    // next to the new one.
    await Future.wait<void>([
      ?transferReceiver?.dispose(),
      ?connection?.close(),
    ]);
  }

  void _log(String message, {bool isError = false}) {
    emit({'kind': 'log', 'message': message, 'error': isError});
  }

  LastActivity _sentTextActivity(String text, ActivityOutcome outcome) {
    return LastActivity(
      direction: ActivityDirection.sent,
      summary: 'text (${text.length} chars)',
      counterpart: knownCounterpart,
      timestamp: DateTime.now(),
      outcome: outcome,
      excerpt: activityExcerpt(text),
    );
  }

  String _counterpartForOrigin(String origin) {
    if (origin == 'laptop' || origin.trim().isEmpty) return knownCounterpart;
    return origin;
  }

  /// Decoded size of the base64 ciphertext — the bytes that crossed the wire.
  int _payloadSizeBytes(String base64Payload) {
    final padding = base64Payload.endsWith('==')
        ? 2
        : base64Payload.endsWith('=')
        ? 1
        : 0;
    return (base64Payload.length ~/ 4) * 3 - padding;
  }

  Future<void> _publishStatus(ConnectionStatus status) async {
    _lastStatus = status;
    emit({'kind': 'status', 'status': status.name});
    // With the laptop away, the notification stays "offline" between retries
    // instead of flipping to "connecting" and back every half minute.
    if (status == ConnectionStatus.searching && _reconnectAttempt > 1) return;
    final (title, text) = _notificationCopy(status);
    await _notify(title, text, 'status ${status.name}');
  }

  (String, String) _notificationCopy(ConnectionStatus status) {
    final title = switch (status) {
      ConnectionStatus.connected => 'Vidyut connected',
      ConnectionStatus.searching => 'Vidyut connecting',
      ConnectionStatus.offline => 'Vidyut offline',
    };
    if (_clipboardPaused) {
      final base = switch (status) {
        ConnectionStatus.connected => 'Connected to laptop.',
        ConnectionStatus.searching => 'Looking for the laptop relay...',
        ConnectionStatus.offline => 'Relay unreachable.',
      };
      return (title, '$base Clipboard sync paused.');
    }
    if (_screenshotPaused) {
      // The paused state is persistent and recovery-worthy (§5), so it
      // overrides the connection copy (#33 decision 3).
      final base = switch (status) {
        ConnectionStatus.connected => 'Synced with laptop.',
        ConnectionStatus.searching => 'Looking for the laptop relay...',
        ConnectionStatus.offline => 'Relay unreachable.',
      };
      return (title, '$base Auto-push paused — allow all photos.');
    }
    // Connection state only, zero-tap copy (#33 decision 3): no per-event
    // text updates.
    final text = switch (status) {
      ConnectionStatus.connected => 'Syncing clipboard & screenshots',
      ConnectionStatus.searching => 'Looking for the laptop relay...',
      ConnectionStatus.offline =>
        'Relay unreachable. Open the app to reconnect.',
    };
    return (title, text);
  }
}
