import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/transfer/phone_transfer_hasher.dart';

void main() {
  const mebibyte = 1024 * 1024;

  for (final size in [3, mebibyte + 5]) {
    test('hashes $size bytes added in pieces', () async {
      final bytes = Uint8List.fromList(List.generate(size, (i) => i & 255));
      final digest = RunningSha256(expectedBytes: size);

      await digest.add(bytes.sublist(0, 2));
      await digest.add(bytes.sublist(2));

      expect(await digest.close(), sha256.convert(bytes).toString());
      digest.dispose();
    });
  }

  test('disposing fails the work in flight instead of hanging', () async {
    final digest = RunningSha256(expectedBytes: 10 * mebibyte);
    final adding = digest.add(Uint8List(10 * mebibyte));
    digest.dispose();

    await expectLater(adding, throwsStateError);
    await expectLater(digest.close(), throwsStateError);
  });

  test('hashes a file from disk', () async {
    final directory = await Directory.systemTemp.createTemp('vidyut-hash-');
    final bytes = Uint8List.fromList(List.generate(700000, (i) => i & 255));
    final file = File('${directory.path}/a file with # and spaces.bin');
    await file.writeAsBytes(bytes);

    expect(await hashFileSha256(file.path), sha256.convert(bytes).toString());
    await directory.delete(recursive: true);
  });
}
