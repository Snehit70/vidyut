import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:vidyut_clipboard/vidyut_clipboard.dart';

import '../shared/image_probe.dart';
import '../shared/payload_crypto.dart';
import '../shared/wire.dart';
import 'received_image_repository.dart';
import 'received_text_repository.dart';

/// Notification payload marking "tap to copy the latest received text".
const copyLatestTextNotificationPayload = 'vidyut.copy-latest-text';

/// Notification payload marking "tap to copy the latest received image".
const copyLatestImageNotificationPayload = 'vidyut.copy-latest-image';

/// Notification payload marking "open the clipboard permission settings"
/// (the one-time MIUI hint).
const openClipboardPermissionNotificationPayload =
    'vidyut.open-clipboard-permission';

/// How a direct clipboard write resolved (zero-tap-receive D3).
enum ClipboardWriteOutcome {
  /// The channel returned success; on AOSP this is trustworthy.
  confirmed,

  /// `SecurityException` from `setPrimaryClip` — MIUI's privacy layer.
  blocked,

  /// `MissingPluginException` — the plugin didn't register in this isolate.
  /// A regression, not device policy.
  wiringBug,

  /// Any other write error (missing file, provider rejection, ...).
  failed,
}

abstract interface class AndroidClipboard {
  /// With [html], apps that paste formatting get it; the rest get [text].
  Future<void> writeText(String text, {String? html});
}

/// Writes text through the `vidyut/clipboard` channel. The plugin hosts
/// the channel from application context, so this works in the UI isolate and
/// the foreground-service isolate alike (unlike `Clipboard.setData`, whose
/// Android handler only attaches to activity-backed engines).
class FlutterAndroidClipboard implements AndroidClipboard {
  const FlutterAndroidClipboard([this._clipboard = const VidyutClipboard()]);

  final VidyutClipboard _clipboard;

  @override
  Future<void> writeText(String text, {String? html}) =>
      _clipboard.writeText(text, html: html);
}

abstract interface class AndroidImageClipboard {
  Future<void> writeImage(ReceivedImage image);
}

/// Writes an image to the Android clipboard through the `vidyut/clipboard`
/// channel: the Kotlin side wraps the file in a FileProvider content URI and
/// sets it as ClipData. Hosted by the vidyut_clipboard plugin, so it works
/// from both engines.
class ChannelAndroidImageClipboard implements AndroidImageClipboard {
  const ChannelAndroidImageClipboard([
    this._clipboard = const VidyutClipboard(),
  ]);

  final VidyutClipboard _clipboard;

  @override
  Future<void> writeImage(ReceivedImage image) {
    return _clipboard.writeImage(path: image.path, mime: image.mime);
  }
}

abstract interface class PayloadNotifier {
  Future<void> showTextReceipt(String preview, {required bool copied});

  Future<void> showImageReceipt(String mime, {required bool copied});

  /// Normal-importance, one-time hint that MIUI blocked the write; its tap
  /// opens the clipboard permission settings.
  Future<void> showMiuiClipboardHint();
}

class LocalPayloadNotifier implements PayloadNotifier {
  LocalPayloadNotifier({
    FlutterLocalNotificationsPlugin? plugin,
    this.showSuccessReceipts = true,
    this.requestPermissionOnInit = true,
  }) : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;

  /// The `showReceiveNotifications` setting. Suppresses success receipts
  /// only — failure receipts always show, because when the direct write
  /// fails the notification tap is the only delivery path.
  final bool showSuccessReceipts;

  /// The foreground service isolate has no activity to anchor a permission
  /// prompt; the UI requests notification permission before starting it.
  final bool requestPermissionOnInit;
  bool _initialized = false;

  /// Fixed ids: receipts replace in place so a burst of payloads doesn't
  /// stack (only the latest payload is copyable from the repository anyway);
  /// the MIUI hint gets its own slot.
  static const receiptNotificationId = 4201;
  static const miuiHintNotificationId = 4202;

  /// Quiet receipts (zero-tap-receive D4): no sound, no heads-up. Channel
  /// importance is fixed at creation, so the quiet behavior needs this new
  /// channel; the old alerting `vidyut_payloads` channel is deleted on
  /// upgrade in [_ensureInitialized].
  static const _receiptDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      'vidyut_receipts',
      'Vidyut receipts',
      channelDescription:
          'Quiet receipts for payloads received from the laptop',
      importance: Importance.low,
      priority: Priority.low,
    ),
  );

  static const _hintDetails = NotificationDetails(
    android: AndroidNotificationDetails(
      'vidyut_hints',
      'Vidyut permission hints',
      channelDescription:
          'Action-needed hints, e.g. clipboard access blocked by the device',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
    ),
  );

  @override
  Future<void> showTextReceipt(String preview, {required bool copied}) {
    return _showReceipt(
      copied: copied,
      description: preview.isEmpty ? 'Text' : preview,
      payload: copyLatestTextNotificationPayload,
    );
  }

  @override
  Future<void> showImageReceipt(String mime, {required bool copied}) {
    return _showReceipt(
      copied: copied,
      description: 'Image ($mime)',
      payload: copyLatestImageNotificationPayload,
    );
  }

  @override
  Future<void> showMiuiClipboardHint() async {
    await _ensureInitialized();
    await _plugin.show(
      id: miuiHintNotificationId,
      title: 'Allow clipboard access for Vidyut',
      body:
          'The device blocked a background clipboard write. Tap to open '
          'settings and enable the Clipboard permission.',
      payload: openClipboardPermissionNotificationPayload,
      notificationDetails: _hintDetails,
    );
  }

  /// D4 carve-out: the receive-notifications toggle suppresses success
  /// receipts only; a failure receipt is the payload's delivery path.
  @visibleForTesting
  static bool shouldShowReceipt({
    required bool copied,
    required bool showSuccessReceipts,
  }) {
    return !copied || showSuccessReceipts;
  }

  Future<void> _showReceipt({
    required bool copied,
    required String description,
    required String payload,
  }) async {
    if (!shouldShowReceipt(
      copied: copied,
      showSuccessReceipts: showSuccessReceipts,
    )) {
      return;
    }
    await _ensureInitialized();
    await _plugin.show(
      id: receiptNotificationId,
      title: copied ? 'Copied from laptop' : 'Received from laptop',
      body: copied ? description : 'Tap to copy — $description',
      payload: payload,
      notificationDetails: _receiptDetails,
    );
  }

  Future<void> _ensureInitialized() async {
    if (_initialized) return;
    await _plugin.initialize(
      settings: const InitializationSettings(
        android: AndroidInitializationSettings('@drawable/ic_notification'),
      ),
    );
    final android = _plugin
        .resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin
        >();
    // Pre-receipt installs created this high-importance channel; Android
    // won't lower a channel's importance, so it has to go.
    await android?.deleteNotificationChannel(channelId: 'vidyut_payloads');
    if (requestPermissionOnInit) {
      await android?.requestNotificationsPermission();
    }
    _initialized = true;
  }
}

class PayloadReceiveResult {
  const PayloadReceiveResult._(
    this.received,
    this.message, {
    this.excerpt,
    this.imagePath,
    this.mime,
    this.byteSize,
    this.width,
    this.height,
  });

  const PayloadReceiveResult.received(
    String message, {
    String? excerpt,
    String? imagePath,
    String? mime,
    int? byteSize,
    int? width,
    int? height,
  }) : this._(
         true,
         message,
         excerpt: excerpt,
         imagePath: imagePath,
         mime: mime,
         byteSize: byteSize,
         width: width,
         height: height,
       );

  const PayloadReceiveResult.failed(String message) : this._(false, message);

  final bool received;
  final String message;
  final String? excerpt;
  final String? imagePath;
  final String? mime;
  final int? byteSize;
  final int? width;
  final int? height;
}

/// Activity shows two lines of a text. The full text lives in
/// [ReceivedTextRepository], so carrying more only makes every activity write,
/// read and isolate message as large as the copy itself.
const maxExcerptChars = 300;

String activityExcerpt(String text) {
  if (text.length <= maxExcerptChars) return text;
  // By rune, so a character outside the basic plane is never cut in half.
  return String.fromCharCodes(text.runes.take(maxExcerptChars));
}

typedef PayloadReceiverLog = void Function(String message, {bool isError});

class PayloadReceiver {
  const PayloadReceiver({
    required this.crypto,
    required this.clipboard,
    required this.imageClipboard,
    required this.notifier,
    required this.receivedTextRepository,
    required this.receivedImageRepository,
    this.hasShownMiuiClipboardHint,
    this.markMiuiClipboardHintShown,
    this.onClipboardBlocked,
    this.log,
  });

  final PayloadCrypto crypto;
  final AndroidClipboard clipboard;
  final AndroidImageClipboard imageClipboard;
  final PayloadNotifier notifier;
  final ReceivedTextRepository receivedTextRepository;
  final ReceivedImageRepository receivedImageRepository;

  /// Persisted "hint already shown" flag; when these are left null the
  /// one-time MIUI hint is disabled.
  final Future<bool> Function()? hasShownMiuiClipboardHint;
  final Future<void> Function()? markMiuiClipboardHintShown;

  /// Fired on every blocked clipboard write (not just the first): the
  /// onboarding checklist un-checks its self-reported MIUI Clipboard item so
  /// it re-flags ⚠ (onboarding spec D5 feedback loop).
  final Future<void> Function()? onClipboardBlocked;

  /// Debug-log sink; the wiring-bug outcome logs loudly through this.
  final PayloadReceiverLog? log;

  /// Frames are opened concurrently, so a large image can finish after the
  /// text copied next. [superseded] answers whether a newer copy has arrived;
  /// if so this one is kept for Activity but never reaches the clipboard.
  Future<PayloadReceiveResult> receive({
    required PayloadFrame frame,
    required String pairingSecret,
    bool Function()? superseded,
  }) async {
    try {
      final plaintext = await crypto.decrypt(
        frame: frame,
        pairingSecret: pairingSecret,
      );
      // The clipboard write does not wait for storage, but the receipt waits
      // for both: whatever happens to the write, the notification tap can
      // always re-copy from the repository.
      switch (frame.type) {
        // A link is text as far as this device is concerned: it lands in the
        // clipboard and shows a receipt. The browser half is the laptop's job,
        // and it keys off the type rather than the content.
        case PayloadType.link:
        case PayloadType.text:
          final text = utf8.decode(plaintext);
          final html = await _openHtml(frame, pairingSecret);
          if (superseded?.call() ?? false) {
            await receivedTextRepository.saveToHistory(text, id: frame.nonce);
            return PayloadReceiveResult.received(
              'Text received; a newer copy replaced it.',
              excerpt: activityExcerpt(text),
            );
          }
          final saved = receivedTextRepository.saveLatest(
            text,
            id: frame.nonce,
          );
          // Awaited below; until then a failure must not count as unhandled.
          saved.ignore();
          final outcome = await _tryWrite(
            () => clipboard.writeText(text, html: html),
          );
          await saved;
          await notifier.showTextReceipt(
            _preview(text),
            copied: outcome == ClipboardWriteOutcome.confirmed,
          );
          await _maybeShowMiuiHint(outcome);
          return PayloadReceiveResult.received(
            _message(frame.type == PayloadType.link ? 'Link' : 'Text', outcome),
            excerpt: activityExcerpt(text),
          );
        case PayloadType.image:
          final image = await receivedImageRepository.stage(
            plaintext,
            frame.mime,
            id: frame.nonce,
          );
          final probe = ImageProbe.fromBytes(plaintext);
          if (superseded?.call() ?? false) {
            await receivedImageRepository.commit(image, latest: false);
            return PayloadReceiveResult.received(
              'Image received; a newer copy replaced it.',
              imagePath: image.path,
              mime: frame.mime.isEmpty ? null : frame.mime,
              byteSize: plaintext.length,
              width: probe.width,
              height: probe.height,
            );
          }
          final outcome = await _tryWrite(
            () => imageClipboard.writeImage(image),
          );
          await receivedImageRepository.commit(image);
          await notifier.showImageReceipt(
            frame.mime,
            copied: outcome == ClipboardWriteOutcome.confirmed,
          );
          await _maybeShowMiuiHint(outcome);
          return PayloadReceiveResult.received(
            _message('Image', outcome),
            imagePath: image.path,
            mime: frame.mime.isEmpty ? null : frame.mime,
            byteSize: plaintext.length,
            width: probe.width,
            height: probe.height,
          );
      }
    } on Object catch (error) {
      return PayloadReceiveResult.failed('Receive failed: $error');
    }
  }

  /// The frame's formatting, or null to write plain text. A broken
  /// alternative costs the formatting, never the text.
  Future<String?> _openHtml(PayloadFrame frame, String pairingSecret) async {
    final alt = frame.alt;
    if (frame.type != PayloadType.text || alt == null) return null;
    try {
      final html = await crypto.decryptAlternative(
        frame: frame,
        alternative: alt,
        pairingSecret: pairingSecret,
      );
      return utf8.decode(html);
    } on Object catch (error) {
      log?.call('Formatting dropped, writing plain text: $error');
      return null;
    }
  }

  /// Resolves the direct write to the D3 taxonomy. MIUI's silent no-op is
  /// not detectable from the background (read-back needs focus), so "no
  /// exception" counts as confirmed.
  Future<ClipboardWriteOutcome> _tryWrite(Future<void> Function() write) async {
    try {
      await write();
      return ClipboardWriteOutcome.confirmed;
    } on MissingPluginException {
      log?.call(
        'Clipboard channel missing in this isolate (MissingPluginException): '
        'the vidyut_clipboard plugin failed to register. This is a wiring '
        'regression, not device policy.',
        isError: true,
      );
      return ClipboardWriteOutcome.wiringBug;
    } on PlatformException catch (error) {
      if (error.code == VidyutClipboard.blockedErrorCode) {
        log?.call('Clipboard write blocked by the device: ${error.message}');
        return ClipboardWriteOutcome.blocked;
      }
      log?.call('Clipboard write failed: $error', isError: true);
      return ClipboardWriteOutcome.failed;
    } on Object catch (error) {
      log?.call('Clipboard write failed: $error', isError: true);
      return ClipboardWriteOutcome.failed;
    }
  }

  Future<void> _maybeShowMiuiHint(ClipboardWriteOutcome outcome) async {
    if (outcome != ClipboardWriteOutcome.blocked) return;
    await onClipboardBlocked?.call();
    final hasShown = hasShownMiuiClipboardHint;
    final markShown = markMiuiClipboardHintShown;
    if (hasShown == null || markShown == null) return;
    if (await hasShown()) return;
    await markShown();
    await notifier.showMiuiClipboardHint();
  }

  String _message(String what, ClipboardWriteOutcome outcome) {
    return switch (outcome) {
      ClipboardWriteOutcome.confirmed => '$what copied from laptop.',
      ClipboardWriteOutcome.blocked =>
        '$what received — clipboard blocked by the device. '
            'Tap the notification to copy.',
      ClipboardWriteOutcome.wiringBug || ClipboardWriteOutcome.failed =>
        '$what received. Tap the notification to copy.',
    };
  }

  String _preview(String text) {
    final compact = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (compact.length <= 80) return compact;
    return '${compact.substring(0, 77)}...';
  }
}

class PayloadReceiveController {
  PayloadReceiveController({
    required this.frames,
    required this.pairingSecret,
    required this.receiver,
    this.isSuperseded,
    this.onResult,
  });

  final Stream<PayloadFrame> frames;
  final String pairingSecret;
  final PayloadReceiver receiver;

  /// Whether a frame newer than this one has arrived. Asked just before the
  /// clipboard write; see [PayloadReceiver.receive].
  final bool Function(PayloadFrame frame)? isSuperseded;
  final void Function(PayloadFrame frame, PayloadReceiveResult result)?
  onResult;
  StreamSubscription<PayloadFrame>? _subscription;

  void start() {
    _subscription = frames.listen((frame) {
      unawaited(_receive(frame));
    });
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
  }

  Future<void> _receive(PayloadFrame frame) async {
    final result = await receiver.receive(
      frame: frame,
      pairingSecret: pairingSecret,
      superseded: () => isSuperseded?.call(frame) ?? false,
    );
    onResult?.call(frame, result);
  }
}
