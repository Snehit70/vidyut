import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/receive/payload_receiver.dart';
import 'package:vidyut/src/receive/received_image_repository.dart';
import 'package:vidyut/src/receive/received_text_repository.dart';
import 'package:vidyut/src/shared/payload_crypto.dart';
import 'package:vidyut/src/shared/wire.dart';
import 'package:vidyut_clipboard/vidyut_clipboard.dart';

void main() {
  late Directory tempDir;

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('vidyut_receive_test');
  });

  tearDown(() async {
    await tempDir.delete(recursive: true);
  });

  ReceivedImageRepository imageRepository(ReceivedPayloadStorage storage) {
    return ReceivedImageRepository(
      storage,
      directoryProvider: () async => tempDir,
    );
  }

  Future<PayloadFrame> textFrame(String text, {int ts = 1800000400000}) {
    return PayloadCrypto().encrypt(
      metadata: PayloadMetadata(
        type: PayloadType.text,
        mime: 'text/plain',
        origin: 'laptop',
        ts: ts,
      ),
      plaintext: text.codeUnits,
      pairingSecret: 'pairing-secret',
    );
  }

  Future<PayloadFrame> imageFrame(
    List<int> bytes,
    String mime, {
    int ts = 1800000400001,
  }) {
    return PayloadCrypto().encrypt(
      metadata: PayloadMetadata(
        type: PayloadType.image,
        mime: mime,
        origin: 'laptop',
        ts: ts,
      ),
      plaintext: bytes,
      pairingSecret: 'pairing-secret',
    );
  }

  group('formatted text', () {
    Future<PayloadFrame> formattedFrame(String text, String html) async {
      final crypto = PayloadCrypto();
      final frame = await textFrame(text);
      return frame.copyWith(
        alt: await crypto.encryptAlternative(
          frame: frame,
          mime: PayloadAlternative.htmlMime,
          plaintext: html.codeUnits,
          pairingSecret: 'pairing-secret',
        ),
      );
    }

    PayloadReceiver receiverFor(
      FakeAndroidClipboard clipboard,
      MemoryReceivedPayloadStorage storage, {
      List<String>? logs,
    }) {
      return PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: clipboard,
        imageClipboard: FakeAndroidImageClipboard(),
        notifier: FakePayloadNotifier(),
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
        log: (message, {isError = false}) => logs?.add(message),
      );
    }

    test(
      'writes the HTML with the text and keeps the text as history',
      () async {
        final clipboard = FakeAndroidClipboard();
        final storage = MemoryReceivedPayloadStorage();

        final result = await receiverFor(clipboard, storage).receive(
          frame: await formattedFrame('bold', '<b>bold</b>'),
          pairingSecret: 'pairing-secret',
        );

        expect(result.received, isTrue);
        expect(clipboard.text, 'bold');
        expect(clipboard.html, '<b>bold</b>');
        expect(await ReceivedTextRepository(storage).loadLatest(), 'bold');
      },
    );

    test('writes plain text when the formatting does not open', () async {
      final clipboard = FakeAndroidClipboard();
      final logs = <String>[];
      final frame = await formattedFrame('bold', '<b>bold</b>');
      // An alternative lifted from another frame fails its associated data.
      final other = await textFrame('bold', ts: 1800000400099);

      final result =
          await receiverFor(
            clipboard,
            MemoryReceivedPayloadStorage(),
            logs: logs,
          ).receive(
            frame: other.copyWith(alt: frame.alt),
            pairingSecret: 'pairing-secret',
          );

      expect(result.received, isTrue);
      expect(clipboard.text, 'bold');
      expect(clipboard.html, isNull);
      expect(logs.single, startsWith('Formatting dropped'));
    });
  });

  test(
    'decrypts incoming text, stores it, and writes the Android clipboard',
    () async {
      final clipboard = FakeAndroidClipboard();
      final notifier = FakePayloadNotifier();
      final storage = MemoryReceivedPayloadStorage();
      final receiver = PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: clipboard,
        imageClipboard: FakeAndroidImageClipboard(),
        notifier: notifier,
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
      );

      final result = await receiver.receive(
        frame: await textFrame('hello phone'),
        pairingSecret: 'pairing-secret',
      );

      expect(result.received, isTrue);
      expect(result.message, 'Text copied from laptop.');
      expect(result.excerpt, 'hello phone');
      expect(clipboard.text, 'hello phone');
      expect(await ReceivedTextRepository(storage).loadLatest(), 'hello phone');
      expect(notifier.textReceipts.single, (
        preview: 'hello phone',
        copied: true,
      ));
    },
  );

  test(
    'still receives when the background clipboard write fails outright',
    () async {
      final notifier = FakePayloadNotifier();
      final storage = MemoryReceivedPayloadStorage();
      final logs = <({String message, bool isError})>[];
      final receiver = PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: ThrowingAndroidClipboard(StateError('write refused')),
        imageClipboard: FakeAndroidImageClipboard(),
        notifier: notifier,
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
        log: (message, {isError = false}) =>
            logs.add((message: message, isError: isError)),
      );

      final result = await receiver.receive(
        frame: await textFrame('blocked write', ts: 1800000400004),
        pairingSecret: 'pairing-secret',
      );

      expect(result.received, isTrue);
      expect(result.message, 'Text received. Tap the notification to copy.');
      expect(
        await ReceivedTextRepository(storage).loadLatest(),
        'blocked write',
      );
      expect(notifier.textReceipts.single, (
        preview: 'blocked write',
        copied: false,
      ));
      expect(notifier.miuiHintCount, 0);
      expect(logs.single.isError, isTrue);
    },
  );

  test(
    'a SecurityException-blocked write shows the MIUI hint exactly once',
    () async {
      final notifier = FakePayloadNotifier();
      final storage = MemoryReceivedPayloadStorage();
      var hintShown = false;
      var blockedCallbacks = 0;
      final receiver = PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: ThrowingAndroidClipboard(
          PlatformException(
            code: VidyutClipboard.blockedErrorCode,
            message: 'MIUI denied it',
          ),
        ),
        imageClipboard: FakeAndroidImageClipboard(),
        notifier: notifier,
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
        hasShownMiuiClipboardHint: () async => hintShown,
        markMiuiClipboardHintShown: () async => hintShown = true,
        onClipboardBlocked: () async => blockedCallbacks += 1,
      );

      final first = await receiver.receive(
        frame: await textFrame('first', ts: 1800000400010),
        pairingSecret: 'pairing-secret',
      );
      final second = await receiver.receive(
        frame: await textFrame('second', ts: 1800000400011),
        pairingSecret: 'pairing-secret',
      );

      expect(first.received, isTrue);
      expect(
        first.message,
        'Text received — clipboard blocked by the device. '
        'Tap the notification to copy.',
      );
      expect(second.received, isTrue);
      expect(notifier.textReceipts, hasLength(2));
      expect(notifier.textReceipts.every((receipt) => !receipt.copied), isTrue);
      expect(notifier.miuiHintCount, 1);
      expect(hintShown, isTrue);
      // The un-check hook fires on every block, not just the first (D5).
      expect(blockedCallbacks, 2);
    },
  );

  test(
    'a MissingPluginException is logged loudly as a wiring bug, no MIUI hint',
    () async {
      final notifier = FakePayloadNotifier();
      final storage = MemoryReceivedPayloadStorage();
      final logs = <({String message, bool isError})>[];
      final receiver = PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: ThrowingAndroidClipboard(
          MissingPluginException('no handler'),
        ),
        imageClipboard: FakeAndroidImageClipboard(),
        notifier: notifier,
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
        hasShownMiuiClipboardHint: () async => false,
        markMiuiClipboardHintShown: () async {},
        log: (message, {isError = false}) =>
            logs.add((message: message, isError: isError)),
      );

      final result = await receiver.receive(
        frame: await textFrame('lost write', ts: 1800000400012),
        pairingSecret: 'pairing-secret',
      );

      expect(result.received, isTrue);
      expect(result.message, 'Text received. Tap the notification to copy.');
      expect(notifier.miuiHintCount, 0);
      expect(logs.single.isError, isTrue);
      expect(logs.single.message, contains('MissingPluginException'));
      expect(logs.single.message, contains('regression'));
    },
  );

  test(
    'stores an incoming image and writes it to the clipboard when allowed',
    () async {
      final imageClipboard = FakeAndroidImageClipboard();
      final notifier = FakePayloadNotifier();
      final storage = MemoryReceivedPayloadStorage();
      final receiver = PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: FakeAndroidClipboard(),
        imageClipboard: imageClipboard,
        notifier: notifier,
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
      );

      final result = await receiver.receive(
        frame: await imageFrame([1, 2, 3, 4], 'image/png'),
        pairingSecret: 'pairing-secret',
      );

      expect(result.received, isTrue);
      expect(result.message, 'Image copied from laptop.');
      expect(result.excerpt, isNull);
      expect(result.mime, 'image/png');
      expect(result.byteSize, 4);
      expect(result.width, isNull);
      expect(result.height, isNull);
      expect(notifier.imageReceipts.single, (mime: 'image/png', copied: true));
      final written = imageClipboard.images.single;
      expect(written.mime, 'image/png');
      expect(await File(written.path).readAsBytes(), [1, 2, 3, 4]);
      expect(result.imagePath, written.path);
      final stored = await imageRepository(storage).loadLatest();
      expect(stored?.path, written.path);
    },
  );

  test(
    'a blocked image write shows a failure receipt and the one-time hint',
    () async {
      final notifier = FakePayloadNotifier();
      final storage = MemoryReceivedPayloadStorage();
      var hintShown = false;
      final receiver = PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: FakeAndroidClipboard(),
        imageClipboard: ThrowingAndroidImageClipboard(
          PlatformException(code: VidyutClipboard.blockedErrorCode),
        ),
        notifier: notifier,
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
        hasShownMiuiClipboardHint: () async => hintShown,
        markMiuiClipboardHintShown: () async => hintShown = true,
      );

      final result = await receiver.receive(
        frame: await imageFrame([9, 8, 7], 'image/jpeg', ts: 1800000400005),
        pairingSecret: 'pairing-secret',
      );

      expect(result.received, isTrue);
      expect(
        result.message,
        'Image received — clipboard blocked by the device. '
        'Tap the notification to copy.',
      );
      expect(notifier.imageReceipts.single, (
        mime: 'image/jpeg',
        copied: false,
      ));
      expect(notifier.miuiHintCount, 1);
      final stored = await imageRepository(storage).loadLatest();
      expect(stored?.mime, 'image/jpeg');
      expect(await File(stored!.path).readAsBytes(), [9, 8, 7]);
    },
  );

  test('writes the clipboard before storage has finished', () async {
    final clipboard = FakeAndroidClipboard();
    final notifier = FakePayloadNotifier();
    final storage = GatedStorage();
    final receiver = PayloadReceiver(
      crypto: PayloadCrypto(),
      clipboard: clipboard,
      imageClipboard: FakeAndroidImageClipboard(),
      notifier: notifier,
      receivedTextRepository: ReceivedTextRepository(storage),
      receivedImageRepository: imageRepository(storage),
    );

    final receiving = receiver.receive(
      frame: await textFrame('quick', ts: 1800000400020),
      pairingSecret: 'pairing-secret',
    );
    await clipboard.written.future;

    // The receipt's tap copies from storage, so it has to wait.
    await pumpEventQueue();
    expect(clipboard.text, 'quick');
    expect(notifier.textReceipts, isEmpty);

    storage.gate.complete();
    expect((await receiving).received, isTrue);
    expect(notifier.textReceipts, hasLength(1));
    expect(await ReceivedTextRepository(storage).loadLatest(), 'quick');
  });

  test('keeps a replaced copy for Activity but off the clipboard', () async {
    final clipboard = FakeAndroidClipboard();
    final imageClipboard = FakeAndroidImageClipboard();
    final notifier = FakePayloadNotifier();
    final storage = MemoryReceivedPayloadStorage();
    final receiver = PayloadReceiver(
      crypto: PayloadCrypto(),
      clipboard: clipboard,
      imageClipboard: imageClipboard,
      notifier: notifier,
      receivedTextRepository: ReceivedTextRepository(storage),
      receivedImageRepository: imageRepository(storage),
    );
    final text = await textFrame('older', ts: 1800000400021);
    final image = await imageFrame([1, 2], 'image/png', ts: 1800000400022);

    for (final frame in [text, image]) {
      final result = await receiver.receive(
        frame: frame,
        pairingSecret: 'pairing-secret',
        superseded: () => true,
      );
      expect(result.received, isTrue);
    }

    expect(clipboard.text, isNull);
    expect(imageClipboard.images, isEmpty);
    expect(notifier.textReceipts, isEmpty);
    expect(notifier.imageReceipts, isEmpty);
    expect(await ReceivedTextRepository(storage).loadById(text.nonce), 'older');
    expect(await imageRepository(storage).loadById(image.nonce), isNotNull);
    expect(await ReceivedTextRepository(storage).loadLatest(), isNull);
    expect(await imageRepository(storage).loadLatest(), isNull);
  });

  test('caps the excerpt without splitting a character', () {
    expect(activityExcerpt('short'), 'short');
    final capped = activityExcerpt('\u{1F600}' * 1000);
    expect(capped.runes, hasLength(maxExcerptChars));
    expect(capped.runes.toSet(), {0x1F600});
  });

  test('reports a clear receive failure for a wrong pairing secret', () async {
    final storage = MemoryReceivedPayloadStorage();
    final receiver = PayloadReceiver(
      crypto: PayloadCrypto(),
      clipboard: FakeAndroidClipboard(),
      imageClipboard: FakeAndroidImageClipboard(),
      notifier: FakePayloadNotifier(),
      receivedTextRepository: ReceivedTextRepository(storage),
      receivedImageRepository: imageRepository(storage),
    );
    final frame = await textFrame('secret text', ts: 1800000400002);

    final result = await receiver.receive(
      frame: frame,
      pairingSecret: 'wrong-secret',
    );

    expect(result.received, isFalse);
    expect(result.message, startsWith('Receive failed:'));
  });

  test('the receive-notifications toggle suppresses success receipts only', () {
    expect(
      LocalPayloadNotifier.shouldShowReceipt(
        copied: true,
        showSuccessReceipts: false,
      ),
      isFalse,
    );
    expect(
      LocalPayloadNotifier.shouldShowReceipt(
        copied: false,
        showSuccessReceipts: false,
      ),
      isTrue,
    );
    expect(
      LocalPayloadNotifier.shouldShowReceipt(
        copied: true,
        showSuccessReceipts: true,
      ),
      isTrue,
    );
  });

  test('a text a newer copy replaced stays off the clipboard', () async {
    final clipboard = FakeAndroidClipboard();
    final storage = MemoryReceivedPayloadStorage();
    final notifier = FakePayloadNotifier();
    final repository = ReceivedTextRepository(storage);
    await repository.saveLatest('newer', id: 'newer-id');
    final frame = await textFrame('older');

    final result =
        await PayloadReceiver(
          crypto: PayloadCrypto(),
          clipboard: clipboard,
          imageClipboard: FakeAndroidImageClipboard(),
          notifier: notifier,
          receivedTextRepository: repository,
          receivedImageRepository: imageRepository(storage),
        ).receive(
          frame: frame,
          pairingSecret: 'pairing-secret',
          superseded: () => true,
        );

    expect(result.received, isTrue);
    expect(clipboard.text, isNull);
    expect(await repository.loadLatest(), 'newer');
    // Activity can still copy it.
    expect(await repository.loadById(frame.nonce), 'older');
  });

  test('an excerpt is short and never splits a character', () {
    expect(activityExcerpt('short'), 'short');
    final excerpt = activityExcerpt('😀' * (maxExcerptChars + 1));
    expect(excerpt, '😀' * maxExcerptChars);
  });

  test('receive controller handles frames from the relay stream', () async {
    final frames = StreamController<PayloadFrame>();
    final results = <PayloadReceiveResult>[];
    final resultCompleter = Completer<void>();
    final clipboard = FakeAndroidClipboard();
    final storage = MemoryReceivedPayloadStorage();
    final controller = PayloadReceiveController(
      frames: frames.stream,
      pairingSecret: 'pairing-secret',
      receiver: PayloadReceiver(
        crypto: PayloadCrypto(),
        clipboard: clipboard,
        imageClipboard: FakeAndroidImageClipboard(),
        notifier: FakePayloadNotifier(),
        receivedTextRepository: ReceivedTextRepository(storage),
        receivedImageRepository: imageRepository(storage),
      ),
      onResult: (frame, result) {
        results.add(result);
        resultCompleter.complete();
      },
    );
    final frame = await textFrame('from stream', ts: 1800000400003);

    controller.start();
    frames.add(frame);
    await resultCompleter.future;

    expect(clipboard.text, 'from stream');
    expect(results.single.received, isTrue);
    await controller.dispose();
    await frames.close();
  });
}

/// Holds every write until [gate] completes, like secure storage on a phone.
class GatedStorage extends MemoryReceivedPayloadStorage {
  final gate = Completer<void>();

  @override
  Future<void> write(String key, String value) async {
    await gate.future;
    await super.write(key, value);
  }
}

class FakeAndroidClipboard implements AndroidClipboard {
  String? text;
  String? html;
  final written = Completer<void>();

  @override
  Future<void> writeText(String text, {String? html}) async {
    this.text = text;
    this.html = html;
    if (!written.isCompleted) written.complete();
  }
}

class ThrowingAndroidClipboard implements AndroidClipboard {
  ThrowingAndroidClipboard(this.error);

  final Object error;

  @override
  Future<void> writeText(String text, {String? html}) async {
    throw error;
  }
}

class FakeAndroidImageClipboard implements AndroidImageClipboard {
  final images = <ReceivedImage>[];

  @override
  Future<void> writeImage(ReceivedImage image) async {
    images.add(image);
  }
}

class ThrowingAndroidImageClipboard implements AndroidImageClipboard {
  ThrowingAndroidImageClipboard(this.error);

  final Object error;

  @override
  Future<void> writeImage(ReceivedImage image) async {
    throw error;
  }
}

class FakePayloadNotifier implements PayloadNotifier {
  final textReceipts = <({String preview, bool copied})>[];
  final imageReceipts = <({String mime, bool copied})>[];
  int miuiHintCount = 0;

  @override
  Future<void> showTextReceipt(String preview, {required bool copied}) async {
    textReceipts.add((preview: preview, copied: copied));
  }

  @override
  Future<void> showImageReceipt(String mime, {required bool copied}) async {
    imageReceipts.add((mime: mime, copied: copied));
  }

  @override
  Future<void> showMiuiClipboardHint() async {
    miuiHintCount += 1;
  }
}
