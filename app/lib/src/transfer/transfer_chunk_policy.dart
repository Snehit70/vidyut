import 'dart:math';

abstract final class TransferChunkPolicy {
  static const legacyBytes = 256 * 1024;
  static const preferredBytes = 1024 * 1024;

  static int negotiate(Object? advertisedBytes, {required int localMaximum}) {
    if (advertisedBytes is! int || advertisedBytes <= 0) {
      return min(localMaximum, legacyBytes);
    }
    return min(localMaximum, advertisedBytes);
  }

  /// How long one upload may take before the connection counts as dead.
  ///
  /// The reply only comes after the whole chunk has arrived, and after the
  /// last chunk the laptop also reads the finished file back to verify it. A
  /// fixed limit failed slow links and large files at the same offset on
  /// every retry.
  static Duration uploadTimeout({
    required int chunkBytes,
    required int verifiedBytes,
  }) => Duration(
    seconds:
        30 +
        (chunkBytes / _slowestLinkBytesPerSecond).ceil() +
        (verifiedBytes / _slowestVerifyBytesPerSecond).ceil(),
  );

  static const _slowestLinkBytesPerSecond = 16 * 1024;
  static const _slowestVerifyBytesPerSecond = 40 * 1024 * 1024;
}
