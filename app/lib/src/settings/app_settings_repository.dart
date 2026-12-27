import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'app_settings.dart';
import 'clipboard_pause.dart';

abstract interface class AppSettingsStorage {
  Future<String?> read(String key);

  Future<void> write(String key, String value);
}

class SecureAppSettingsStorage implements AppSettingsStorage {
  const SecureAppSettingsStorage([
    this._storage = const FlutterSecureStorage(),
  ]);

  final FlutterSecureStorage _storage;

  @override
  Future<String?> read(String key) => _storage.read(key: key);

  @override
  Future<void> write(String key, String value) {
    return _storage.write(key: key, value: value);
  }
}

class MemoryAppSettingsStorage implements AppSettingsStorage {
  final Map<String, String> _values = {};

  @override
  Future<String?> read(String key) async => _values[key];

  @override
  Future<void> write(String key, String value) async {
    _values[key] = value;
  }
}

class AppSettingsRepository {
  const AppSettingsRepository(this._storage);

  static const _themeModeKey = 'vidyut.settings.themeMode';
  static const _showReceiveNotificationsKey =
      'vidyut.settings.showReceiveNotifications';
  static const _showPersistentSendNotificationKey =
      'vidyut.settings.showPersistentSendNotification';
  static const _autoPushScreenshotsKey = 'vidyut.settings.autoPushScreenshots';
  static const _enableClipboardAutoSendKey =
      'vidyut.settings.enableClipboardAutoSend';
  static const _forwardVerificationCodesKey =
      'vidyut.settings.forwardVerificationCodes';
  static const _openLinksOnLaptopKey = 'vidyut.settings.openLinksOnLaptop';
  static const _miuiClipboardHintShownKey =
      'vidyut.settings.miuiClipboardHintShown';
  static const _receiveFilesKey = 'vidyut.settings.receiveFiles';
  static const _fileTransferAlertsKey = 'vidyut.settings.fileTransferAlerts';
  static const _allowMeteredFileTransfersKey =
      'vidyut.settings.allowMeteredFileTransfers';
  static const _maxTransferFileBytesKey =
      'vidyut.settings.maxTransferFileBytes';
  static const _mirrorFrameRateKey = 'vidyut.settings.mirrorFrameRate';

  final AppSettingsStorage _storage;

  Future<AppSettings> load() async {
    final values = await Future.wait([
      _storage.read(_showReceiveNotificationsKey),
      _storage.read(_showPersistentSendNotificationKey),
      _storage.read(_autoPushScreenshotsKey),
      _storage.read(_enableClipboardAutoSendKey),
      _storage.read(_receiveFilesKey),
      _storage.read(_fileTransferAlertsKey),
      _storage.read(_allowMeteredFileTransfersKey),
      _storage.read(_maxTransferFileBytesKey),
      _storage.read(_themeModeKey),
      _storage.read(_forwardVerificationCodesKey),
      _storage.read(_openLinksOnLaptopKey),
      _storage.read(_mirrorFrameRateKey),
    ]);
    return AppSettings(
      showReceiveNotifications: _readBool(values[0], fallback: true),
      showPersistentSendNotification: _readBool(values[1], fallback: true),
      autoPushScreenshots: _readBool(values[2], fallback: true),
      // Default off (D1): a normal install is unaffected.
      enableClipboardAutoSend: _readBool(values[3], fallback: false),
      receiveFiles: _readBool(values[4], fallback: true),
      fileTransferAlerts: _readBool(values[5], fallback: true),
      allowMeteredFileTransfers: _readBool(values[6], fallback: true),
      maxTransferFileBytes: int.tryParse(values[7] ?? '') ?? 1024 * 1024 * 1024,
      themeMode: _readThemeMode(values[8]),
      // Default off: reading notifications is never on by surprise.
      forwardVerificationCodes: _readBool(values[9], fallback: false),
      openLinksOnLaptop: _readBool(values[10], fallback: true),
      mirrorFrameRate: _readMirrorFrameRate(values[11]),
    );
  }

  Future<void> save(AppSettings settings) async {
    await Future.wait([
      _storage.write(_themeModeKey, settings.themeMode.name),
      _storage.write(
        _showReceiveNotificationsKey,
        settings.showReceiveNotifications.toString(),
      ),
      _storage.write(
        _showPersistentSendNotificationKey,
        settings.showPersistentSendNotification.toString(),
      ),
      _storage.write(
        _autoPushScreenshotsKey,
        settings.autoPushScreenshots.toString(),
      ),
      _storage.write(
        _enableClipboardAutoSendKey,
        settings.enableClipboardAutoSend.toString(),
      ),
      _storage.write(
        _forwardVerificationCodesKey,
        settings.forwardVerificationCodes.toString(),
      ),
      _storage.write(
        _openLinksOnLaptopKey,
        settings.openLinksOnLaptop.toString(),
      ),
      _storage.write(_receiveFilesKey, settings.receiveFiles.toString()),
      _storage.write(
        _fileTransferAlertsKey,
        settings.fileTransferAlerts.toString(),
      ),
      _storage.write(
        _allowMeteredFileTransfersKey,
        settings.allowMeteredFileTransfers.toString(),
      ),
      _storage.write(
        _maxTransferFileBytesKey,
        settings.maxTransferFileBytes.toString(),
      ),
      _storage.write(_mirrorFrameRateKey, settings.mirrorFrameRate.toString()),
    ]);
  }

  static int _readMirrorFrameRate(String? value) {
    final rate = int.tryParse(value ?? '');
    return AppSettings.mirrorFrameRates.contains(rate) ? rate! : 30;
  }

  static AppThemeMode _readThemeMode(String? value) {
    return switch (value) {
      'light' => AppThemeMode.light,
      'dark' => AppThemeMode.dark,
      _ => AppThemeMode.system,
    };
  }

  /// Whether the one-time "MIUI blocked the clipboard write" hint has been
  /// shown. Kept out of [AppSettings]: it is service-side bookkeeping, not a
  /// user choice, and writing it alone can't clobber a concurrent [save].
  Future<bool> miuiClipboardHintShown() async {
    return _readBool(
      await _storage.read(_miuiClipboardHintShownKey),
      fallback: false,
    );
  }

  Future<void> markMiuiClipboardHintShown() {
    return _storage.write(_miuiClipboardHintShownKey, 'true');
  }

  static const _onboardingCompleteKey = 'vidyut.settings.onboardingComplete';

  /// Whether the first-run wizard has been completed (onboarding spec D1).
  /// Kept out of [AppSettings] like the hint flag: it is written from its own
  /// flow and must not clobber a concurrent [save].
  Future<bool> onboardingComplete() async {
    return _readBool(
      await _storage.read(_onboardingCompleteKey),
      fallback: false,
    );
  }

  Future<void> markOnboardingComplete() {
    return _storage.write(_onboardingCompleteKey, 'true');
  }

  static const _clipboardPauseKey = 'vidyut.settings.clipboardPause';

  /// The phone's clipboard pause. Kept out of [AppSettings]: it is a passing
  /// state, toggled from Home, and must not clobber a concurrent [save].
  Future<PhoneClipboardPause> loadClipboardPause() async {
    return PhoneClipboardPause.decode(await _storage.read(_clipboardPauseKey));
  }

  Future<void> saveClipboardPause(PhoneClipboardPause pause) {
    return _storage.write(_clipboardPauseKey, pause.encode());
  }

  static String _miuiFlagKey(MiuiSetupFlag flag) =>
      'vidyut.settings.miuiSetup.${flag.name}';

  /// Self-reported MIUI setup checkboxes (onboarding spec D5). Stored per
  /// item so the service isolate can un-check just the clipboard one on a
  /// `SecurityException` without racing the UI's writes.
  Future<Map<MiuiSetupFlag, bool>> loadMiuiSetupFlags() async {
    final values = await Future.wait(
      MiuiSetupFlag.values.map((flag) => _storage.read(_miuiFlagKey(flag))),
    );
    return {
      for (final (index, flag) in MiuiSetupFlag.values.indexed)
        flag: _readBool(values[index], fallback: false),
    };
  }

  Future<void> saveMiuiSetupFlag(MiuiSetupFlag flag, bool value) {
    return _storage.write(_miuiFlagKey(flag), value.toString());
  }
}

bool _readBool(String? value, {required bool fallback}) {
  if (value == null) return fallback;
  return value == 'true';
}
