import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:vidyut_files/vidyut_files.dart';

import '../pairing/pairing_code.dart';
import '../shared/relay_connection.dart';
import '../shared/transfer_crypto.dart';
import '../shared/transfer_http_auth.dart';
import '../shared/wire.dart';
import 'phone_transfer_hasher.dart';
import 'transfer_chunk_policy.dart';
import 'transfer_history.dart';

class PhoneTransferReceiver {
  PhoneTransferReceiver({
    required this.history,
    TransferCrypto? crypto,
    this.maxFileBytes = 1024 * 1024 * 1024,
    this.chunkBytes = TransferChunkPolicy.preferredBytes,
    this.rootDirectory,
    this.onEvent,
    this.onBatchResult,
    this.receiveEnabled,
    this.maximumFileBytes,
    this.publisher,
    this.notifier,
    this.alertsEnabled,
    this.networkAllowed,
    this.destinationAvailable,
    this.retryBackoff = const [
      Duration(milliseconds: 250),
      Duration(seconds: 1),
      Duration(seconds: 2),
    ],
    HttpClient? httpClient,
  }) : crypto = crypto ?? TransferCrypto(),
       _httpClient = httpClient ?? HttpClient();

  final TransferHistoryRepository history;
  final TransferCrypto crypto;
  final int maxFileBytes;
  final int chunkBytes;
  final Future<Directory> Function()? rootDirectory;
  final void Function(String message, {bool isError})? onEvent;
  final FutureOr<void> Function(PhoneTransferBatch batch)? onBatchResult;
  final Future<bool> Function()? receiveEnabled;
  final Future<int> Function()? maximumFileBytes;
  final ReceivedFilePublisher? publisher;
  final TransferNotifier? notifier;
  final Future<bool> Function()? alertsEnabled;
  final Future<bool> Function()? networkAllowed;
  final Future<bool> Function()? destinationAvailable;

  /// Waits before asking again for a chunk that a network error interrupted.
  final List<Duration> retryBackoff;
  final HttpClient _httpClient;
  StreamSubscription<Map<String, Object?>>? _subscription;
  Future<void> _serial = Future.value();
  bool _disposed = false;
  final _disposal = Completer<void>();

  /// Whether the laptop serves the range after the one it has confirmed. Most
  /// refuse it, and are then only asked once per connection.
  bool _servesNextRange = true;

  void start(RelayConnection connection, PairingCode pairing) {
    if (_disposed) {
      throw StateError('PhoneTransferReceiver has been disposed.');
    }
    _subscription = connection.transferControls.listen((message) {
      if (_disposed) return;
      if (message['kind'] != 'transfer_offer') return;
      _serial = _serial.then((_) async {
        try {
          await _receiveOffer(connection, pairing, message['offer']);
        } on _TransferCancelled {
          // Teardown intentionally aborts the active receive without
          // publishing a stale failure for the retired relay session.
        } on Object catch (error) {
          if (!_disposed) {
            onEvent?.call('File transfer failed: $error', isError: true);
          }
        }
      });
    });
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _disposal.complete();
    final subscription = _subscription;
    _subscription = null;
    // Close before awaiting [_serial] so an in-flight HTTP request is
    // interrupted immediately instead of holding reconnect teardown until its
    // request timeout expires.
    _httpClient.close(force: true);
    await subscription?.cancel();
    await _serial;
  }

  Future<void> _receiveOffer(
    RelayConnection connection,
    PairingCode pairing,
    Object? rawOffer,
  ) async {
    _throwIfDisposed();
    TransferOffer offer;
    try {
      offer = TransferOffer.fromJson(rawOffer);
      if (offer.direction != TransferDirection.laptopToPhone) return;
    } on Object catch (error) {
      onEvent?.call('Rejected invalid file offer: $error', isError: true);
      return;
    }
    if (receiveEnabled != null && !await receiveEnabled!()) {
      _throwIfDisposed();
      for (final file in offer.files) {
        connection.sendTransferControl({
          'v': 1,
          'kind': 'transfer_pause',
          'transferId': offer.transferId,
          'fileId': file.fileId,
        });
      }
      return;
    }
    if (networkAllowed != null && !await networkAllowed!()) {
      _throwIfDisposed();
      for (final file in offer.files) {
        connection.sendTransferControl({
          'v': 1,
          'kind': 'transfer_pause',
          'transferId': offer.transferId,
          'fileId': file.fileId,
        });
      }
      onEvent?.call('File transfer paused on a metered network.');
      return;
    }
    if (destinationAvailable != null && !await destinationAvailable!()) {
      _throwIfDisposed();
      for (final file in offer.files) {
        connection.sendTransferControl({
          'v': 1,
          'kind': 'transfer_pause',
          'transferId': offer.transferId,
          'fileId': file.fileId,
        });
      }
      onEvent?.call(
        'File transfer paused. Choose an available receive folder.',
        isError: true,
      );
      return;
    }
    final effectiveMax = maximumFileBytes == null
        ? maxFileBytes
        : await maximumFileBytes!();
    _throwIfDisposed();
    final root = await (rootDirectory ?? _defaultRoot)();
    _throwIfDisposed();
    await root.create(recursive: true);
    crypto.prepareKey(
      pairingSecret: pairing.secret,
      transferId: offer.transferId,
    );
    var batch = await _existingOrCreate(offer);
    var handledFile = false;
    for (var index = 0; index < offer.files.length; index++) {
      final offeredFile = offer.files[index];
      // The laptop repeats the whole offer for each file it moves on to. One
      // that is already here would be downloaded again, refused, and recorded
      // as failed.
      if (batch.files[index].status == PhoneTransferStatus.completed) continue;
      handledFile = true;
      if (offeredFile.size > effectiveMax) {
        _throwIfDisposed();
        connection.sendTransferControl({
          'v': 1,
          'kind': 'transfer_file_failed',
          'transferId': offer.transferId,
          'fileId': offeredFile.fileId,
          'code': 'file_too_large',
          'actualBytes': offeredFile.size,
          'limitBytes': effectiveMax,
        });
        batch = await _failFile(
          batch,
          index,
          'file_too_large',
          errorOrigin: 'local',
          errorCategory: 'local_preparation',
          errorDetail: 'The file exceeds the phone receive limit.',
          errorContext: {
            'actualBytes': offeredFile.size,
            'limitBytes': effectiveMax,
          },
        );
        continue;
      }
      var record = batch.files[index];
      final partial = File('${root.path}/.${offeredFile.fileId}.vidyut-part');
      var offset = await partial.exists() ? await partial.length() : 0;
      if (offset > offeredFile.size) {
        await partial.delete();
        offset = 0;
      }
      record = record.copyWith(
        status: PhoneTransferStatus.active,
        confirmedOffset: offset,
      );
      batch = await _replaceFile(
        batch,
        index,
        record,
        // One request finishes the rest, and that is written as completed.
        persist: offeredFile.size - offset > chunkBytes,
      );
      _throwIfDisposed();
      connection.sendTransferControl({
        'v': 1,
        'kind': 'transfer_accept',
        'transferId': offer.transferId,
        'fileId': offeredFile.fileId,
        'confirmedOffset': offset,
        'maxChunkBytes': chunkBytes,
      });

      try {
        var lastOffset = offset;
        var lastCheckpointOffset = offset;
        var lastCheckpoint = DateTime.now();
        final sink = await partial.open(mode: FileMode.writeOnlyAppend);
        // The next chunk is requested while this one is decrypted and
        // written, so the network is not idle during disk and crypto work.
        Future<_DownloadChunk>? nextChunk;
        var nextOffset = -1;
        Future<_DownloadChunk> fetch(int at) {
          final request = _getChunk(
            pairing: pairing,
            transferId: offer.transferId,
            fileId: offeredFile.fileId,
            offset: at,
          );
          // Errors surface when the chunk is used; a dropped one is moot.
          unawaited(request.then<void>((_) {}, onError: (Object _) {}));
          return request;
        }

        try {
          while (offset < offeredFile.size || offeredFile.size == 0) {
            _throwIfDisposed();
            final pending = nextChunk;
            nextChunk = null;
            final response = await _confirmedChunk(
              pending != null && nextOffset == offset ? pending : null,
              () => fetch(offset),
            );
            _throwIfDisposed();
            final following = offset + response.chunk.plaintextBytes;
            if (_servesNextRange &&
                !response.eof &&
                following < offeredFile.size) {
              nextOffset = following;
              nextChunk = fetch(following);
            }
            final plaintext = await crypto.decrypt(
              chunk: response.chunk,
              pairingSecret: pairing.secret,
            );
            _throwIfDisposed();
            await sink.writeFrom(plaintext);
            _throwIfDisposed();
            offset += plaintext.length;
            if (offset <= lastOffset && !response.eof) {
              throw const FormatException('chunk_made_no_progress');
            }
            lastOffset = offset;
            record = record.copyWith(confirmedOffset: offset);
            // Resume reads the partial file's length, so the record and the
            // disk only need a checkpoint now and then, not every chunk.
            final now = DateTime.now();
            final last = response.eof || offset == offeredFile.size;
            final checkpoint =
                last ||
                offset - lastCheckpointOffset >= _checkpointBytes ||
                now.difference(lastCheckpoint) >= _checkpointInterval;
            if (checkpoint) {
              await sink.flush();
              lastCheckpointOffset = offset;
              lastCheckpoint = now;
            }
            batch = await _replaceFile(
              batch,
              index,
              record,
              // The verified result is written right after the last chunk.
              persist: checkpoint && !last,
            );
            _throwIfDisposed();
            connection.sendTransferControl({
              'v': 1,
              'kind': 'transfer_progress',
              'transferId': offer.transferId,
              'fileId': offeredFile.fileId,
              'confirmedOffset': offset,
            });
            if (response.eof) break;
          }
        } finally {
          final pending = nextChunk;
          if (pending != null) {
            await pending.then<void>((_) {}, onError: (Object _) {});
          }
          await sink.close();
        }
        _throwIfDisposed();
        final digest = await hashFileSha256(partial.path);
        _throwIfDisposed();
        if (digest != offeredFile.sha256 || offset != offeredFile.size) {
          if (await partial.exists()) await partial.delete();
          throw const FormatException('hash_mismatch');
        }
        final privateDestination = await _finalize(
          partial,
          root,
          offeredFile.filename,
          offeredFile.folder,
        );
        if (offeredFile.lastModifiedKnown) {
          await privateDestination.setLastModified(
            DateTime.fromMillisecondsSinceEpoch(offeredFile.lastModifiedMs),
          );
        }
        final destination = publisher == null
            ? privateDestination.path
            : await publisher!.publish(
                sourcePath: privateDestination.path,
                filename: offeredFile.filename,
                mime: offeredFile.mime,
                lastModifiedMs: offeredFile.lastModifiedKnown
                    ? offeredFile.lastModifiedMs
                    : null,
                folder: offeredFile.folder,
              );
        record = record.copyWith(
          status: PhoneTransferStatus.completed,
          confirmedOffset: offeredFile.size,
          destinationPath: destination,
        );
        batch = await _replaceFile(batch, index, record);
        if (!_disposed) {
          connection.sendTransferControl({
            'v': 1,
            'kind': 'transfer_file_complete',
            'transferId': offer.transferId,
            'fileId': offeredFile.fileId,
            'sha256': digest,
          });
          onEvent?.call('Received ${offeredFile.filename}');
        }
      } on _TransferCancelled {
        return;
      } on Object catch (error) {
        if (_disposed) return;
        final code = error.toString().contains('hash_mismatch')
            ? 'hash_mismatch'
            : 'receive_failed';
        batch = await _failFile(
          batch,
          index,
          code,
          errorOrigin: 'local',
          errorCategory: code == 'hash_mismatch' ? 'integrity' : 'internal',
          errorDetail: 'Phone could not receive ${offeredFile.filename}.',
        );
        connection.sendTransferControl({
          'v': 1,
          'kind': 'transfer_file_failed',
          'transferId': offer.transferId,
          'fileId': offeredFile.fileId,
          'code': code,
        });
        onEvent?.call(
          'Could not receive ${offeredFile.filename}: $error',
          isError: true,
        );
      }
    }
    if (!handledFile) return;
    final failed = batch.files.any(
      (file) => file.status == PhoneTransferStatus.failed,
    );
    batch = batch.copyWith(
      status: failed
          ? PhoneTransferStatus.completedWithIssues
          : PhoneTransferStatus.completed,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    await history.upsert(batch);
    try {
      await onBatchResult?.call(batch);
    } catch (error) {
      onEvent?.call(
        'Activity recording failed after receiving the batch: $error',
        isError: true,
      );
    }
    if (notifier != null && (alertsEnabled == null || await alertsEnabled!())) {
      _throwIfDisposed();
      await notifier!.showBatchResult(
        filenames: batch.files.map((file) => file.filename).toList(),
        failed: failed,
      );
    }
  }

  void _throwIfDisposed() {
    if (_disposed) throw const _TransferCancelled();
  }

  /// The chunk at the offset this phone has just confirmed.
  ///
  /// The confirmation travels over the WebSocket and the request over HTTP, so
  /// the laptop can see the request first and refuse it. That only needs a
  /// moment. A dropped connection gets a few more tries as well: failing the
  /// file here would throw away a download that can carry on.
  Future<_DownloadChunk> _confirmedChunk(
    Future<_DownloadChunk>? prefetched,
    Future<_DownloadChunk> Function() fetch,
  ) async {
    if (prefetched != null) {
      try {
        return await prefetched;
      } on _RangeNotConfirmed {
        _servesNextRange = false;
      } on Object catch (error) {
        if (!_isTransient(error)) rethrow;
      }
    }
    final waited = Stopwatch()..start();
    var confirmationDelay = const Duration(milliseconds: 2);
    var retries = 0;
    while (true) {
      _throwIfDisposed();
      final Duration delay;
      try {
        return await fetch();
      } on _RangeNotConfirmed {
        if (waited.elapsed > _confirmationTimeout) rethrow;
        delay = confirmationDelay;
        if (confirmationDelay < const Duration(milliseconds: 250)) {
          confirmationDelay *= 2;
        }
      } on Object catch (error) {
        if (!_isTransient(error) || retries == retryBackoff.length) rethrow;
        delay = retryBackoff[retries++];
      }
      await Future.any([Future<void>.delayed(delay), _disposal.future]);
    }
  }

  static bool _isTransient(Object error) =>
      error is SocketException ||
      error is HttpException ||
      error is TimeoutException;

  /// Whether the laptop refused [offset] only because it has not seen it
  /// confirmed yet. When it is ahead instead, waiting cannot help.
  static bool _isUnconfirmedRange(String body, int offset) {
    try {
      final json = jsonDecode(body);
      if (json is! Map || json['code'] != 'offset_not_confirmed') return false;
      final confirmed = json['confirmedOffset'];
      return confirmed is int && confirmed < offset;
    } on FormatException {
      return false;
    }
  }

  Future<_DownloadChunk> _getChunk({
    required PairingCode pairing,
    required String transferId,
    required String fileId,
    required int offset,
  }) async {
    final path = '/transfer/v1/$transferId/$fileId?offset=$offset';
    final auth = await createTransferHttpAuth(
      pairingSecret: pairing.secret,
      method: 'GET',
      pathAndQuery: path,
    );
    final request = await _httpClient.getUrl(
      Uri.parse('http://${pairing.host}:${pairing.port}$path'),
    );
    auth.headers.forEach(request.headers.set);
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      final body = await utf8.decodeStream(
        response.timeout(const Duration(seconds: 30)),
      );
      if (_isUnconfirmedRange(body, offset)) throw const _RangeNotConfirmed();
      throw StateError(body);
    }
    final nonce = response.headers.value('x-vidyut-nonce');
    final responseOffset = int.tryParse(
      response.headers.value('x-vidyut-offset') ?? '',
    );
    final plaintextBytes = int.tryParse(
      response.headers.value('x-vidyut-plaintext-bytes') ?? '',
    );
    if (nonce == null ||
        responseOffset != offset ||
        plaintextBytes == null ||
        plaintextBytes < 0 ||
        plaintextBytes > chunkBytes) {
      throw const FormatException('Invalid encrypted chunk headers.');
    }
    final ciphertext = await response
        .timeout(const Duration(seconds: 30))
        .fold<BytesBuilder>(
          BytesBuilder(copy: false),
          (bytes, chunk) => bytes..add(chunk),
        )
        .then((bytes) => bytes.takeBytes());
    return _DownloadChunk(
      chunk: EncryptedTransferChunk(
        transferId: transferId,
        fileId: fileId,
        offset: offset,
        plaintextBytes: plaintextBytes,
        nonce: nonce,
        ciphertext: ciphertext,
      ),
      eof: response.headers.value('x-vidyut-eof') == 'true',
    );
  }

  Future<PhoneTransferBatch> _existingOrCreate(TransferOffer offer) async {
    final existing = await history.loadBatch(offer.transferId);
    if (existing != null) return existing;
    final now = DateTime.now().millisecondsSinceEpoch;
    final batch = PhoneTransferBatch(
      transferId: offer.transferId,
      batchId: offer.batchId,
      direction: PhoneTransferDirection.received,
      createdAtMs: offer.createdAtMs,
      updatedAtMs: now,
      status: PhoneTransferStatus.queued,
      files: offer.files
          .map(
            (file) => PhoneTransferFile(
              fileId: file.fileId,
              filename: file.filename,
              mime: file.mime,
              size: file.size,
              lastModifiedMs: file.lastModifiedMs,
              lastModifiedKnown: file.lastModifiedKnown,
              sha256: file.sha256,
              status: PhoneTransferStatus.queued,
              confirmedOffset: 0,
            ),
          )
          .toList(),
    );
    await history.upsert(batch);
    return batch;
  }

  Future<PhoneTransferBatch> _replaceFile(
    PhoneTransferBatch batch,
    int index,
    PhoneTransferFile file, {
    bool persist = true,
  }) async {
    final files = [...batch.files]..[index] = file;
    final updated = batch.copyWith(
      files: files,
      status: PhoneTransferStatus.active,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    if (persist) await history.upsert(updated);
    return updated;
  }

  Future<PhoneTransferBatch> _failFile(
    PhoneTransferBatch batch,
    int index,
    String code, {
    String? errorOrigin,
    String? errorCategory,
    String? errorDetail,
    Map<String, Object?>? errorContext,
  }) {
    return _replaceFile(
      batch,
      index,
      batch.files[index].copyWith(
        status: PhoneTransferStatus.failed,
        errorCode: code,
        errorOrigin: errorOrigin,
        errorCategory: errorCategory,
        errorDetail: errorDetail,
        errorContext: errorContext,
      ),
    );
  }

  Future<Directory> _defaultRoot() async {
    final support = await getApplicationSupportDirectory();
    return Directory('${support.path}/vidyut_received_files');
  }
}

abstract interface class TransferNotifier {
  Future<void> showBatchResult({
    required List<String> filenames,
    required bool failed,
  });
}

class LocalTransferNotifier implements TransferNotifier {
  LocalTransferNotifier({FlutterLocalNotificationsPlugin? plugin})
    : _plugin = plugin ?? FlutterLocalNotificationsPlugin();

  final FlutterLocalNotificationsPlugin _plugin;
  bool _initialized = false;

  @override
  Future<void> showBatchResult({
    required List<String> filenames,
    required bool failed,
  }) async {
    if (!_initialized) {
      _initialized = true;
      await _plugin.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('@drawable/ic_notification'),
        ),
      );
    }
    final count = filenames.length;
    await _plugin.show(
      id: 4301,
      title: failed
          ? 'File transfer completed with issues'
          : count == 1
          ? 'File received'
          : '$count files received',
      body: count == 1 ? filenames.first : filenames.take(3).join(', '),
      notificationDetails: const NotificationDetails(
        android: AndroidNotificationDetails(
          'vidyut_file_transfers',
          'Vidyut file transfers',
          channelDescription: 'File transfer completion and failure alerts',
          importance: Importance.defaultImportance,
          priority: Priority.defaultPriority,
        ),
      ),
    );
  }
}

abstract interface class ReceivedFilePublisher {
  /// [folder] is the relative subfolder a pulled laptop folder keeps.
  Future<String> publish({
    required String sourcePath,
    required String filename,
    required String mime,
    required int? lastModifiedMs,
    String? folder,
  });
}

class AndroidReceivedFilePublisher implements ReceivedFilePublisher {
  const AndroidReceivedFilePublisher();

  final VidyutFiles _files = const VidyutFiles();

  @override
  Future<String> publish({
    required String sourcePath,
    required String filename,
    required String mime,
    required int? lastModifiedMs,
    String? folder,
  }) {
    return _files.publish(
      sourcePath: sourcePath,
      filename: filename,
      mime: mime,
      lastModifiedMs: lastModifiedMs,
      folder: folder,
    );
  }
}

/// How often a download writes its progress to disk and to history.
const _checkpointBytes = 4 * 1024 * 1024;
const _checkpointInterval = Duration(seconds: 1);

class _DownloadChunk {
  const _DownloadChunk({required this.chunk, required this.eof});

  final EncryptedTransferChunk chunk;
  final bool eof;
}

/// How long a confirmed offset may take to reach the laptop.
const _confirmationTimeout = Duration(seconds: 15);

class _RangeNotConfirmed implements Exception {
  const _RangeNotConfirmed();

  @override
  String toString() => 'The laptop did not confirm the last chunk.';
}

class _TransferCancelled implements Exception {
  const _TransferCancelled();
}

Future<File> _finalize(
  File partial,
  Directory root,
  String filename,
  String? folder,
) async {
  final directory = folder == null
      ? root
      : await Directory('${root.path}/$folder').create(recursive: true);
  final dot = filename.lastIndexOf('.');
  final stem = dot > 0 ? filename.substring(0, dot) : filename;
  final extension = dot > 0 ? filename.substring(dot) : '';
  for (var suffix = 0; suffix < 10000; suffix++) {
    final candidate = File(
      '${directory.path}/${suffix == 0 ? filename : '$stem ($suffix)$extension'}',
    );
    if (await candidate.exists()) continue;
    return partial.rename(candidate.path);
  }
  throw StateError('Could not resolve a collision-free destination.');
}
