import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as hashes;
import 'package:cryptography/cryptography.dart';

class TransferChunkMetadata {
  const TransferChunkMetadata({
    required this.transferId,
    required this.fileId,
    required this.offset,
    required this.plaintextBytes,
  });

  final String transferId;
  final String fileId;
  final int offset;
  final int plaintextBytes;
}

class EncryptedTransferChunk extends TransferChunkMetadata {
  const EncryptedTransferChunk({
    required super.transferId,
    required super.fileId,
    required super.offset,
    required super.plaintextBytes,
    required this.nonce,
    required this.ciphertext,
  });

  final String nonce;

  /// AES-GCM ciphertext followed by its 16-byte authentication tag.
  final List<int> ciphertext;
}

class TransferCrypto {
  TransferCrypto({Random? random}) : _random = random ?? Random.secure();

  static final _algorithm = AesGcm.with256bits();
  static const _kdfIterations = 200000;
  static const _saltPrefix = 'vidyut-v1-file-transfer';

  /// Enough for the batches that can move at once in both directions; a key
  /// that falls out is only derived again.
  static const _maximumCachedKeys = 8;

  final Random _random;
  final _derivedKeys = <String, Future<SecretKey>>{};

  /// Starts deriving the key for [transferId], so the first chunk does not
  /// wait for it. A failure is left for that chunk to report.
  void prepareKey({required String pairingSecret, required String transferId}) {
    unawaited(
      _deriveKey(
        pairingSecret,
        transferId,
      ).then<void>((_) {}, onError: (Object _) {}),
    );
  }

  Future<EncryptedTransferChunk> encrypt({
    required TransferChunkMetadata metadata,
    required List<int> plaintext,
    required String pairingSecret,
  }) async {
    if (plaintext.length != metadata.plaintextBytes) {
      throw const FormatException(
        'Chunk byte count does not match its metadata.',
      );
    }
    final nonce = _randomBytes(12);
    final nonceBase64 = base64Encode(nonce);
    final box = await _algorithm.encrypt(
      plaintext,
      secretKey: await _deriveKey(pairingSecret, metadata.transferId),
      nonce: nonce,
      aad: _associatedData(metadata, nonceBase64),
    );
    return EncryptedTransferChunk(
      transferId: metadata.transferId,
      fileId: metadata.fileId,
      offset: metadata.offset,
      plaintextBytes: metadata.plaintextBytes,
      nonce: nonceBase64,
      ciphertext: _joinCiphertext(box.cipherText, box.mac.bytes),
    );
  }

  Future<List<int>> decrypt({
    required EncryptedTransferChunk chunk,
    required String pairingSecret,
  }) async {
    if (chunk.ciphertext.length < 16) {
      throw const FormatException('Transfer ciphertext is too short.');
    }
    final macOffset = chunk.ciphertext.length - 16;
    final ciphertext = chunk.ciphertext;
    final plaintext = await _algorithm.decrypt(
      SecretBox(
        ciphertext is Uint8List
            ? Uint8List.sublistView(ciphertext, 0, macOffset)
            : ciphertext.sublist(0, macOffset),
        nonce: base64Decode(chunk.nonce),
        mac: Mac(ciphertext.sublist(macOffset)),
      ),
      secretKey: await _deriveKey(pairingSecret, chunk.transferId),
      aad: _associatedData(chunk, chunk.nonce),
    );
    if (plaintext.length != chunk.plaintextBytes) {
      throw const FormatException(
        'Decrypted chunk byte count does not match its metadata.',
      );
    }
    return plaintext;
  }

  Future<String> sha256Hex(List<int> bytes) async {
    final hash = await Sha256().hash(bytes);
    return hash.bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
  }

  Future<SecretKey> _deriveKey(String pairingSecret, String transferId) {
    final cacheKey = '$pairingSecret\u0000$transferId';
    // Removing and re-adding keeps the map in least-recently-used order.
    final cached = _derivedKeys.remove(cacheKey);
    if (cached != null) return _derivedKeys[cacheKey] = cached;
    final key = _deriveKeyInBackground(
      utf8.encode(pairingSecret),
      utf8.encode('$_saltPrefix\u0000$transferId'),
    );
    _derivedKeys[cacheKey] = key;
    if (_derivedKeys.length > _maximumCachedKeys) {
      _derivedKeys.remove(_derivedKeys.keys.first);
    }
    // A failed derivation must not poison every later chunk and retry.
    key.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_derivedKeys[cacheKey], key)) {
          _derivedKeys.remove(cacheKey);
        }
      },
    );
    return key;
  }

  /// The 200k iterations take long enough to freeze the Files screen, and
  /// cryptography_flutter only has a native path for text passwords; for raw
  /// key bytes it runs Dart on the calling isolate.
  static Future<SecretKey> _deriveKeyInBackground(
    List<int> password,
    List<int> salt,
  ) async {
    return SecretKeyData(
      await Isolate.run(
        () => pbkdf2HmacSha256(
          password: password,
          salt: salt,
          iterations: _kdfIterations,
        ),
        debugName: 'transfer key',
      ),
    );
  }

  List<int> _associatedData(TransferChunkMetadata metadata, String nonce) {
    return utf8.encode(
      jsonEncode({
        'v': 1,
        'transferId': metadata.transferId,
        'fileId': metadata.fileId,
        'offset': metadata.offset,
        'plaintextBytes': metadata.plaintextBytes,
        'nonce': nonce,
      }),
    );
  }

  /// One flat byte buffer; a spread list would hold each byte as a boxed int.
  static Uint8List _joinCiphertext(List<int> cipherText, List<int> mac) {
    return Uint8List(cipherText.length + mac.length)
      ..setRange(0, cipherText.length, cipherText)
      ..setRange(cipherText.length, cipherText.length + mac.length, mac);
  }

  List<int> _randomBytes(int length) {
    return List<int>.generate(length, (_) => _random.nextInt(256));
  }
}

/// PBKDF2-HMAC-SHA256 with a 256-bit output, the same function as
/// [Pbkdf2] computes.
///
/// Every iteration hashes two fixed blocks (the padded keys) before the data.
/// Hashing those once and starting each iteration from the saved state halves
/// the work, and reusing one message buffer avoids allocating per iteration.
Uint8List pbkdf2HmacSha256({
  required List<int> password,
  required List<int> salt,
  required int iterations,
}) {
  final key = password.length > 64
      ? hashes.sha256.convert(password).bytes
      : password;
  final message = Uint32List(64);
  Uint32List keyedState(int pad) {
    final block = ByteData(64);
    for (var i = 0; i < 64; i++) {
      block.setUint8(i, (i < key.length ? key[i] : 0) ^ pad);
    }
    for (var i = 0; i < 16; i++) {
      message[i] = block.getUint32(i * 4);
    }
    final state = Uint32List.fromList(_sha256InitialState);
    _sha256Compress(state, message);
    return state;
  }

  final inner = keyedState(0x36);
  final outer = keyedState(0x5c);
  final first = Uint8List.fromList(
    hashes.Hmac(hashes.sha256, password).convert([...salt, 0, 0, 0, 1]).bytes,
  );
  final firstWords = ByteData.sublistView(first);
  final round = Uint32List(8);
  final result = Uint32List(8);
  for (var i = 0; i < 8; i++) {
    result[i] = round[i] = firstWords.getUint32(i * 4);
  }
  final state = Uint32List(8);
  // A 32-byte digest after the 64-byte key block: 768 bits in all.
  void hashRoundFrom(Uint32List start) {
    for (var i = 0; i < 8; i++) {
      message[i] = round[i];
      state[i] = start[i];
    }
    message[8] = 0x80000000;
    for (var i = 9; i < 15; i++) {
      message[i] = 0;
    }
    message[15] = 768;
    _sha256Compress(state, message);
    for (var i = 0; i < 8; i++) {
      round[i] = state[i];
    }
  }

  for (var iteration = 1; iteration < iterations; iteration++) {
    hashRoundFrom(inner);
    hashRoundFrom(outer);
    for (var i = 0; i < 8; i++) {
      result[i] ^= round[i];
    }
  }
  final bytes = ByteData(32);
  for (var i = 0; i < 8; i++) {
    bytes.setUint32(i * 4, result[i]);
  }
  return bytes.buffer.asUint8List();
}

/// One SHA-256 compression. The first 16 words of [w] are the message block;
/// the rest is scratch space.
void _sha256Compress(Uint32List state, Uint32List w) {
  for (var i = 16; i < 64; i++) {
    final x = w[i - 15];
    final y = w[i - 2];
    final s0 = (x >> 7 | x << 25) ^ (x >> 18 | x << 14) ^ (x >> 3);
    final s1 = (y >> 17 | y << 15) ^ (y >> 19 | y << 13) ^ (y >> 10);
    w[i] = w[i - 16] + (s0 & _mask32) + w[i - 7] + (s1 & _mask32);
  }
  var a = state[0], b = state[1], c = state[2], d = state[3];
  var e = state[4], f = state[5], g = state[6], h = state[7];
  for (var i = 0; i < 64; i++) {
    final s1 = (e >> 6 | e << 26) ^ (e >> 11 | e << 21) ^ (e >> 25 | e << 7);
    final t1 =
        h + (s1 & _mask32) + (g ^ (e & (f ^ g))) + _sha256Rounds[i] + w[i];
    final s0 = (a >> 2 | a << 30) ^ (a >> 13 | a << 19) ^ (a >> 22 | a << 10);
    final t2 = (s0 & _mask32) + ((a & b) | (c & (a | b)));
    h = g;
    g = f;
    f = e;
    e = (d + t1) & _mask32;
    d = c;
    c = b;
    b = a;
    a = (t1 + t2) & _mask32;
  }
  state[0] += a;
  state[1] += b;
  state[2] += c;
  state[3] += d;
  state[4] += e;
  state[5] += f;
  state[6] += g;
  state[7] += h;
}

const _mask32 = 0xffffffff;

const _sha256InitialState = [
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

final _sha256Rounds = Uint32List.fromList(const [
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, //
  0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
  0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
  0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
  0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
  0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);
