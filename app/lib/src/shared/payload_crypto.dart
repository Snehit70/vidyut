import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:cryptography/dart.dart';

import 'wire.dart';

class PayloadCrypto {
  PayloadCrypto({
    Random? random,
    this.workerCipherBytes = defaultWorkerCipherBytes,
  }) : _random = random ?? Random.secure();

  /// `cryptography_flutter` sends nothing this large to the platform cipher.
  /// It falls back to pure Dart on the calling isolate, which takes seconds.
  static const defaultWorkerCipherBytes = 20 * 1024 * 1024;

  /// Base64 at least this long is decoded on a worker isolate.
  static const _workerBase64Chars = 1024 * 1024;

  static final _algorithm = AesGcm.with256bits();
  static const _tagBytes = 16;

  final Random _random;

  /// Payloads at least this large are encrypted and decrypted on a worker
  /// isolate, off the app's main thread.
  final int workerCipherBytes;

  /// PBKDF2 at 200k iterations per call is pure waste when the pairing secret
  /// is fixed — cache the derived key per secret (push spec §4). Keyed rather
  /// than single-slot so a re-pair mid-session can't serve a stale key, and
  /// shared by every instance in the isolate so each share does not pay again.
  static final _derivedKeys = <String, Future<SecretKey>>{};

  /// Derives the key ahead of the first payload, which would otherwise wait
  /// for it. A failure is left for the payload that needs the key to report.
  Future<void> warm(String pairingSecret) async {
    try {
      await _deriveKey(pairingSecret);
    } on Object {
      // Not cached, so the next use tries again.
    }
  }

  Future<PayloadFrame> encrypt({
    required PayloadMetadata metadata,
    required List<int> plaintext,
    required String pairingSecret,
  }) async {
    final nonce = _randomBytes(12);
    final nonceBase64 = base64Encode(nonce);
    final frameMetadata = PayloadFrame(
      type: metadata.type,
      mime: metadata.mime,
      origin: metadata.origin,
      ts: metadata.ts,
      nonce: nonceBase64,
      payload: '',
    );
    return frameMetadata.copyWith(
      payload: await _seal(
        plaintext,
        nonce: nonce,
        aad: utf8.encode(frameMetadata.associatedData()),
        pairingSecret: pairingSecret,
      ),
    );
  }

  Future<List<int>> decrypt({
    required PayloadFrame frame,
    required String pairingSecret,
  }) async {
    final encrypted = await _decodeBase64(frame.payload);
    if (encrypted.length < _tagBytes) {
      throw const FormatException('Payload ciphertext is too short.');
    }
    return _open(
      encrypted,
      nonce: base64Decode(frame.nonce),
      aad: utf8.encode(frame.associatedData()),
      pairingSecret: pairingSecret,
    );
  }

  /// Seals a richer rendering of [frame]'s content. The associated data names
  /// the frame's nonce, so the alternative cannot be moved onto another frame.
  Future<PayloadAlternative> encryptAlternative({
    required PayloadFrame frame,
    required String mime,
    required List<int> plaintext,
    required String pairingSecret,
  }) async {
    final nonce = _randomBytes(12);
    final nonceBase64 = base64Encode(nonce);
    return PayloadAlternative(
      mime: mime,
      nonce: nonceBase64,
      payload: await _seal(
        plaintext,
        nonce: nonce,
        aad: _alternativeAssociatedData(frame, mime, nonceBase64),
        pairingSecret: pairingSecret,
      ),
    );
  }

  Future<List<int>> decryptAlternative({
    required PayloadFrame frame,
    required PayloadAlternative alternative,
    required String pairingSecret,
  }) async {
    final encrypted = await _decodeBase64(alternative.payload);
    if (encrypted.length < _tagBytes) {
      throw const FormatException('Alternative ciphertext is too short.');
    }
    return _open(
      encrypted,
      nonce: base64Decode(alternative.nonce),
      aad: _alternativeAssociatedData(
        frame,
        alternative.mime,
        alternative.nonce,
      ),
      pairingSecret: pairingSecret,
    );
  }

  /// Matches `alternativeAssociatedData` in src/shared/crypto.ts, key order
  /// included.
  List<int> _alternativeAssociatedData(
    PayloadFrame frame,
    String mime,
    String nonce,
  ) {
    return utf8.encode(
      jsonEncode({
        'v': 1,
        'kind': 'alt',
        'mime': mime,
        'nonce': nonce,
        'frameNonce': frame.nonce,
      }),
    );
  }

  /// Base64 of ciphertext then tag, the wire form of an encrypted payload.
  Future<String> _seal(
    List<int> plaintext, {
    required List<int> nonce,
    required List<int> aad,
    required String pairingSecret,
  }) async {
    final key = await _deriveKey(pairingSecret);
    if (plaintext.length >= workerCipherBytes) {
      return _sealOnWorker(plaintext, await key.extractBytes(), nonce, aad);
    }
    final box = await _algorithm.encrypt(
      plaintext,
      secretKey: key,
      nonce: nonce,
      aad: aad,
    );
    return _encodeBox(box);
  }

  Future<List<int>> _open(
    Uint8List encrypted, {
    required List<int> nonce,
    required List<int> aad,
    required String pairingSecret,
  }) async {
    final key = await _deriveKey(pairingSecret);
    if (encrypted.length >= workerCipherBytes) {
      return _openOnWorker(encrypted, await key.extractBytes(), nonce, aad);
    }
    return _algorithm.decrypt(
      _splitBox(encrypted, nonce),
      secretKey: key,
      aad: aad,
    );
  }

  // The worker entry points are static so their closures hold only what they
  // are given; an instance closure would drag the whole object across.

  static Future<String> _sealOnWorker(
    List<int> plaintext,
    List<int> key,
    List<int> nonce,
    List<int> aad,
  ) {
    return Isolate.run(() async {
      final box = await DartAesGcm.with256bits().encrypt(
        plaintext,
        secretKey: SecretKey(key),
        nonce: nonce,
        aad: aad,
      );
      return _encodeBox(box);
    });
  }

  static Future<List<int>> _openOnWorker(
    Uint8List encrypted,
    List<int> key,
    List<int> nonce,
    List<int> aad,
  ) {
    return Isolate.run(
      () => DartAesGcm.with256bits().decrypt(
        _splitBox(encrypted, nonce),
        secretKey: SecretKey(key),
        aad: aad,
      ),
    );
  }

  static Future<Uint8List> _decodeBase64(String source) async {
    if (source.length < _workerBase64Chars) return base64Decode(source);
    return Isolate.run(() => base64Decode(source));
  }

  /// One flat byte buffer; a spread list would hold each byte as a boxed int.
  static String _encodeBox(SecretBox box) {
    final cipherText = box.cipherText;
    final mac = box.mac.bytes;
    return base64Encode(
      Uint8List(cipherText.length + mac.length)
        ..setRange(0, cipherText.length, cipherText)
        ..setRange(cipherText.length, cipherText.length + mac.length, mac),
    );
  }

  static SecretBox _splitBox(Uint8List encrypted, List<int> nonce) {
    final macOffset = encrypted.length - _tagBytes;
    return SecretBox(
      Uint8List.sublistView(encrypted, 0, macOffset),
      nonce: nonce,
      mac: Mac(encrypted.sublist(macOffset)),
    );
  }

  static Future<SecretKey> _deriveKey(String pairingSecret) {
    final cached = _derivedKeys[pairingSecret];
    if (cached != null) return cached;
    final derived = _deriveOnWorker(
      pairingSecret,
    ).then<SecretKey>(SecretKey.new);
    _derivedKeys[pairingSecret] = derived;
    // A failure must not stick, or no payload opens until the app restarts.
    unawaited(
      derived.then<void>(
        (_) {},
        onError: (Object _) {
          if (identical(_derivedKeys[pairingSecret], derived)) {
            _derivedKeys.remove(pairingSecret);
          }
        },
      ),
    );
    return derived;
  }

  /// Runs on a worker because `cryptography_flutter` never sends `deriveKey`
  /// to the platform: on Android it runs the Dart code on the calling isolate,
  /// where it holds the app's main thread for the whole derivation. The worker
  /// also needs none of the pauses that code takes to stay polite.
  static Future<List<int>> _deriveOnWorker(String pairingSecret) {
    return Isolate.run(() async {
      final key =
          await DartPbkdf2(
            macAlgorithm: const DartHmac(DartSha256()),
            iterations: 200000,
            bits: 256,
            pauseFrequency: 0,
          ).deriveKey(
            secretKey: SecretKey(utf8.encode(pairingSecret)),
            nonce: utf8.encode('vidyut-v1-pairing-secret'),
          );
      return key.extractBytes();
    });
  }

  List<int> _randomBytes(int length) {
    return List<int>.generate(length, (_) => _random.nextInt(256));
  }
}
