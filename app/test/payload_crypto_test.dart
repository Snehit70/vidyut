import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/shared/payload_crypto.dart';
import 'package:vidyut/src/shared/wire.dart';

void main() {
  test('round-trips encrypted text payloads', () async {
    final crypto = PayloadCrypto();
    final plaintext = utf8.encode('clipboard text');

    final frame = await crypto.encrypt(
      metadata: const PayloadMetadata(
        type: PayloadType.text,
        mime: 'text/plain',
        origin: 'phone',
        ts: 1800000100000,
      ),
      plaintext: plaintext,
      pairingSecret: 'pairing-secret',
    );

    final decrypted = await crypto.decrypt(
      frame: frame,
      pairingSecret: 'pairing-secret',
    );

    expect(decrypted, plaintext);
  });

  test('round-trips a payload large enough to decode on a worker', () async {
    final crypto = PayloadCrypto();
    final plaintext = List<int>.generate(1024 * 1024, (i) => (i * 31) & 0xff);
    final frame = await crypto.encrypt(
      metadata: const PayloadMetadata(
        type: PayloadType.image,
        mime: 'image/png',
        origin: 'phone',
        ts: 1800000100003,
      ),
      plaintext: plaintext,
      pairingSecret: 'pairing-secret',
    );

    expect(
      await crypto.decrypt(frame: frame, pairingSecret: 'pairing-secret'),
      plaintext,
    );
  });

  test('rejects the wrong pairing secret', () async {
    final crypto = PayloadCrypto();
    final frame = await crypto.encrypt(
      metadata: const PayloadMetadata(
        type: PayloadType.text,
        mime: 'text/plain',
        origin: 'phone',
        ts: 1800000100001,
      ),
      plaintext: utf8.encode('private text'),
      pairingSecret: 'correct-secret',
    );

    expect(
      () => crypto.decrypt(frame: frame, pairingSecret: 'wrong-secret'),
      throwsA(isA<Object>()),
    );
  });

  test('rejects tampered metadata', () async {
    final crypto = PayloadCrypto();
    final frame = await crypto.encrypt(
      metadata: const PayloadMetadata(
        type: PayloadType.image,
        mime: 'image/png',
        origin: 'phone',
        ts: 1800000100002,
      ),
      plaintext: [137, 80, 78, 71],
      pairingSecret: 'pairing-secret',
    );

    expect(
      () => crypto.decrypt(
        frame: frame.copyWith(mime: 'image/jpeg'),
        pairingSecret: 'pairing-secret',
      ),
      throwsA(isA<Object>()),
    );
  });

  test('the worker isolate writes and reads the same wire format', () async {
    const metadata = PayloadMetadata(
      type: PayloadType.image,
      mime: 'image/png',
      origin: 'phone',
      ts: 1800000100003,
    );
    final plaintext = List<int>.generate(4096, (index) => index % 256);
    final inline = PayloadCrypto();
    final worker = PayloadCrypto(workerCipherBytes: 1);

    for (final (writer, reader) in [(worker, inline), (inline, worker)]) {
      final frame = await writer.encrypt(
        metadata: metadata,
        plaintext: plaintext,
        pairingSecret: 'pairing-secret',
      );
      expect(
        await reader.decrypt(frame: frame, pairingSecret: 'pairing-secret'),
        plaintext,
      );
      await expectLater(
        reader.decrypt(
          frame: frame.copyWith(mime: 'image/jpeg'),
          pairingSecret: 'pairing-secret',
        ),
        throwsA(isA<Object>()),
      );
    }
  });
}
