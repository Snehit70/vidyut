// The phone's transfer engine against a laptop that keeps the relay's rules:
// one active file at a time, uploads in order, and downloads only from the
// offset the phone has confirmed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/pairing/pairing_code.dart';
import 'package:vidyut/src/pairing/pairing_repository.dart';
import 'package:vidyut/src/shared/relay_connection.dart';
import 'package:vidyut/src/shared/transfer_crypto.dart';
import 'package:vidyut/src/transfer/phone_transfer_receiver.dart';
import 'package:vidyut/src/transfer/phone_transfer_sender.dart';
import 'package:vidyut/src/transfer/transfer_history.dart';

const _secret = 'pairing-secret';

void main() {
  late Directory directory;
  late _Laptop laptop;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('vidyut-engine-');
    laptop = await _Laptop.start();
  });

  tearDown(() async {
    await laptop.stop();
    await directory.delete(recursive: true);
  });

  Future<PhoneTransferSource> source(String name, int size) async {
    final file = File('${directory.path}/$name');
    await file.writeAsBytes(_content(size));
    return PhoneTransferSource(
      path: file.path,
      filename: name,
      mime: 'application/octet-stream',
    );
  }

  Future<PhoneTransferSender> sender({
    TransferHistoryRepository? history,
    int chunkBytes = 4,
    void Function(PhoneTransferBatch batch)? onTerminal,
  }) async {
    final pairings = PairingRepository(MemoryPairingStorage());
    await pairings.save(laptop.pairing);
    return PhoneTransferSender(
      pairingRepository: pairings,
      connectionFactory: laptop.connect,
      history:
          history ?? TransferHistoryRepository(MemoryTransferHistoryStorage()),
      chunkBytes: chunkBytes,
      reconnectBackoff: const [Duration.zero, Duration.zero],
      onBatchTerminal: onTerminal,
    );
  }

  group('sending', () {
    test('a dropped upload keeps the deferred digest right', () async {
      final send = await sender();
      laptop.dropUploadsAt.add(8);

      final batch = await send.enqueue([await source('a.bin', 40)]);
      final done = await send.waitForTerminal(batch.transferId);

      expect(done.files.single.errorDetail, isNull);
      expect(done.status, PhoneTransferStatus.completed);
      expect(laptop.received.single, _content(40));
      expect(laptop.claimedDigests.single, _digest(_content(40)));
    });

    test('a resumed upload hashes the part the laptop already has', () async {
      final send = await sender();
      laptop.resumeFrom = 12;

      final batch = await send.enqueue([await source('a.bin', 40)]);
      final done = await send.waitForTerminal(batch.transferId);

      expect(done.files.single.errorDetail, isNull);
      expect(laptop.claimedDigests.single, _digest(_content(40)));
    });

    test('a file hashed on its own isolate gets the same digest', () async {
      const size = 700 * 1024 + 3;
      final send = await sender(chunkBytes: 256 * 1024);
      laptop.dropUploadsAt.add(256 * 1024);

      final batch = await send.enqueue([await source('a.bin', size)]);
      final done = await send.waitForTerminal(batch.transferId);

      expect(done.files.single.errorDetail, isNull);
      expect(laptop.claimedDigests.single, _digest(_content(size)));
    });

    test('more files than one offer holds go out in several', () async {
      final send = await sender();
      final sources = [
        for (var i = 0; i < 101; i++) await source('f$i.bin', 1),
      ];

      final batches = await send.enqueueAll(sources);
      expect(batches.map((batch) => batch.files.length), [100, 1]);
      expect(batches.last.files.single.filename, 'f100.bin');

      final done = await send.waitForTerminal(batches.last.transferId);
      expect(done.status, PhoneTransferStatus.completed);
      expect(laptop.received, hasLength(101));
    });

    test('files sent before a failure stay completed', () async {
      final history = TransferHistoryRepository(MemoryTransferHistoryStorage());
      final send = await sender(history: history);
      laptop.rejectFile = 1;

      final batch = await send.enqueue([
        await source('a.bin', 10),
        await source('b.bin', 10),
        await source('c.bin', 10),
      ]);
      await send.waitForTerminal(batch.transferId);
      await pumpEventQueue();

      final files = (await history.load()).single.files;
      expect(files.map((file) => file.status), [
        PhoneTransferStatus.completed,
        PhoneTransferStatus.failed,
        PhoneTransferStatus.failed,
      ]);
      expect(files[1].errorCode, 'insufficient_storage');
    });

    test('a failed batch frees the laptop for the next one', () async {
      final send = await sender();
      laptop.rejectFile = 0;

      final batch = await send.enqueue([
        await source('a.bin', 10),
        await source('b.bin', 10),
      ]);
      await send.waitForTerminal(batch.transferId);
      await pumpEventQueue();

      expect(laptop.cancels, [
        {'v': 1, 'kind': 'transfer_cancel', 'transferId': batch.transferId},
      ]);
    });

    test('cancelling tells the laptop about the whole batch', () async {
      final history = TransferHistoryRepository(MemoryTransferHistoryStorage());
      final send = await sender(history: history);
      final held = laptop.holdUploads();

      final batch = await send.enqueue([
        await source('a.bin', 10),
        await source('b.bin', 10),
      ]);
      await laptop.firstUpload;
      await send.cancelBatch(batch.transferId);
      held.complete();
      await pumpEventQueue();

      expect(laptop.cancels, [
        {'v': 1, 'kind': 'transfer_cancel', 'transferId': batch.transferId},
      ]);
      expect((await history.load()).single.files.map((file) => file.status), [
        PhoneTransferStatus.cancelled,
        PhoneTransferStatus.cancelled,
      ]);
    });

    test(
      'a batch cancelled while it waits its turn is never offered',
      () async {
        final terminal = <String>[];
        final send = await sender(
          onTerminal: (batch) =>
              terminal.add('${batch.transferId} ${batch.status.name}'),
        );
        final held = laptop.holdUploads();

        final first = await send.enqueue([await source('a.bin', 10)]);
        final second = await send.enqueue([await source('b.bin', 10)]);
        await laptop.firstUpload;
        await pumpEventQueue();
        await send.cancelBatch(second.transferId);
        held.complete();
        await send.waitForTerminal(first.transferId);
        await pumpEventQueue();

        expect(laptop.offered, [first.transferId]);
        expect(terminal, [
          '${second.transferId} cancelled',
          '${first.transferId} completed',
        ]);
        expect(laptop.openSessions, 0);
      },
    );

    test('retrying without the source does not block later batches', () async {
      final send = await sender();
      laptop.rejectFile = 0;
      final lost = await source('lost.bin', 10);
      final batch = await send.enqueue([lost]);
      final failed = await send.waitForTerminal(batch.transferId);
      laptop.rejectFile = null;
      await File(lost.path!).delete();

      await expectLater(() => send.retry(failed), throwsStateError);

      expect(
        (await send.waitForTerminal(batch.transferId)).status,
        PhoneTransferStatus.failed,
      );
      final next = await send.enqueue([await source('b.bin', 10)]);
      expect(
        (await send.waitForTerminal(next.transferId)).status,
        PhoneTransferStatus.completed,
      );
    });

    test('a batch that cannot be prepared closes its session', () async {
      final send = await sender();
      final missing = PhoneTransferSource(
        path: '${directory.path}/missing.bin',
        filename: 'missing.bin',
        mime: 'application/octet-stream',
      );

      final batch = await send.enqueue([missing]);
      await send.waitForTerminal(batch.transferId);
      await pumpEventQueue();

      expect(laptop.sessions, 1);
      expect(laptop.openSessions, 0);
    });

    test('resuming keeps the order and skips what was cancelled', () async {
      final storage = MemoryTransferHistoryStorage();
      final history = TransferHistoryRepository(storage);
      Future<PhoneTransferBatch> pending(String id, int createdAtMs) async {
        final file = await source('$id.bin', 10);
        final batch = PhoneTransferBatch(
          transferId: 'transfer_$id',
          batchId: 'batch_$id',
          direction: PhoneTransferDirection.sent,
          createdAtMs: createdAtMs,
          updatedAtMs: createdAtMs,
          status: PhoneTransferStatus.active,
          files: [
            PhoneTransferFile(
              fileId: 'file_$id',
              filename: '$id.bin',
              mime: 'application/octet-stream',
              size: 10,
              lastModifiedMs: 1,
              sha256: '0' * 64,
              status: PhoneTransferStatus.active,
              confirmedOffset: 0,
              sourcePath: file.path,
            ),
          ],
        );
        await history.upsert(batch);
        return batch;
      }

      await pending('first', 1);
      await pending('second', 2);
      await pending('third', 3);
      final send = await sender(history: history);
      final held = laptop.holdUploads();

      final resumed = send.resumePending();
      await laptop.firstUpload;
      await send.cancelBatch('transfer_second');
      final fresh = await send.enqueue([await source('fresh.bin', 10)]);
      held.complete();
      await resumed;
      await send.waitForTerminal(fresh.transferId);

      expect(laptop.offered, [
        'transfer_first',
        'transfer_third',
        fresh.transferId,
      ]);
      expect(
        (await send.waitForTerminal('transfer_second')).status,
        PhoneTransferStatus.cancelled,
      );
    });

    test('history is written once per small file', () async {
      final storage = _CountingStorage();
      final send = await sender(history: TransferHistoryRepository(storage));

      final batch = await send.enqueue([
        for (var index = 0; index < 20; index++)
          await source('small-$index.bin', 3),
      ]);
      final done = await send.waitForTerminal(batch.transferId);

      expect(done.status, PhoneTransferStatus.completed);
      // One per finished file, plus the queued, prepared, active and finished
      // batch.
      expect(storage.writes, lessThanOrEqualTo(24));
      for (final file in done.files) {
        final stages = file.timing!.attempts.single.stages;
        expect(
          stages.keys,
          containsAll([
            TransferTimingStage.offerSent,
            TransferTimingStage.firstPayloadByte,
            TransferTimingStage.durableCompletion,
          ]),
        );
        expect(stages[TransferTimingStage.durableCompletion]!.endMs, isNotNull);
      }
    });
  });

  group('receiving', () {
    Future<(PhoneTransferReceiver, RelayConnection)> receiver(
      TransferHistoryRepository history,
      List<String> errors,
    ) async {
      final connection = laptop.connect(laptop.pairing);
      final receiver = PhoneTransferReceiver(
        history: history,
        chunkBytes: 4,
        rootDirectory: () async => Directory('${directory.path}/received'),
        retryBackoff: const [Duration.zero, Duration.zero],
        onEvent: (message, {isError = false}) {
          if (isError) errors.add(message);
        },
      );
      receiver.start(connection, laptop.pairing);
      await connection.start();
      return (receiver, connection);
    }

    test('waits for the laptop to see each confirmed offset', () async {
      final history = TransferHistoryRepository(MemoryTransferHistoryStorage());
      final errors = <String>[];
      laptop.progressDelay = const Duration(milliseconds: 5);
      final (receive, connection) = await receiver(history, errors);

      laptop.offerDownload(_content(18));
      await laptop.downloadFinished;
      await pumpEventQueue();

      expect(errors, isEmpty);
      expect(
        await File('${directory.path}/received/download.bin').readAsBytes(),
        _content(18),
      );
      expect(
        (await history.load()).single.files.single.status,
        PhoneTransferStatus.completed,
      );
      await receive.dispose();
      await connection.close();
    });

    test('a repeated offer leaves a finished file alone', () async {
      final history = TransferHistoryRepository(MemoryTransferHistoryStorage());
      final errors = <String>[];
      final (receive, connection) = await receiver(history, errors);
      laptop.offerDownload(_content(6));
      await laptop.downloadFinished;
      await pumpEventQueue();

      laptop.offerDownload(_content(6));
      await pumpEventQueue();
      await receive.dispose();

      expect(errors, isEmpty);
      expect(laptop.finishedDownloads, 1);
      expect(
        (await history.load()).single.files.single.status,
        PhoneTransferStatus.completed,
      );
      await connection.close();
    });

    test('asks again for a chunk the network dropped', () async {
      final history = TransferHistoryRepository(MemoryTransferHistoryStorage());
      final errors = <String>[];
      laptop.dropDownloadsAt.addAll([4, 8]);
      final (receive, connection) = await receiver(history, errors);

      laptop.offerDownload(_content(18));
      await laptop.downloadFinished;
      await pumpEventQueue();

      expect(errors, isEmpty);
      expect(
        await File('${directory.path}/received/download.bin').readAsBytes(),
        _content(18),
      );
      await receive.dispose();
      await connection.close();
    });
  });
}

Uint8List _content(int size) =>
    Uint8List.fromList(List.generate(size, (index) => (index * 7 + 3) & 255));

String _digest(List<int> bytes) => sha256.convert(bytes).toString();

class _CountingStorage extends MemoryTransferHistoryStorage {
  int writes = 0;

  @override
  Future<void> writeBatch(String transferId, String value) {
    writes += 1;
    return super.writeBatch(transferId, value);
  }
}

class _Laptop {
  _Laptop._(this._server);

  static Future<_Laptop> start() async {
    final laptop = _Laptop._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    laptop._server.listen(laptop._handle);
    return laptop;
  }

  final HttpServer _server;
  final _crypto = TransferCrypto();
  final _transports = <_LaptopTransport>[];
  final _uploads = <String, BytesBuilder>{};
  final _firstUpload = Completer<void>();
  Completer<void>? _held;

  /// Offsets whose first upload or download loses its connection.
  final dropUploadsAt = <int>[];
  final dropDownloadsAt = <int>[];

  /// What the laptop already holds of an offered file.
  int resumeFrom = 0;

  /// Index of the offered file to refuse.
  int? rejectFile;
  Duration progressDelay = Duration.zero;

  final offered = <String>[];
  final cancels = <Map<String, Object?>>[];
  final claimedDigests = <String>[];
  int sessions = 0;
  int openSessions = 0;

  PairingCode get pairing =>
      PairingCode(host: '127.0.0.1', port: _server.port, secret: _secret);

  List<List<int>> get received =>
      _uploads.values.map((upload) => upload.toBytes()).toList();

  Future<void> get firstUpload => _firstUpload.future;

  Completer<void> holdUploads() => _held = Completer<void>();

  Future<void> stop() => _server.close(force: true);

  RelayConnection connect(PairingCode pairing) {
    sessions += 1;
    openSessions += 1;
    final transport = _LaptopTransport(this);
    _transports.add(transport);
    return RelayConnection(
      pairing: pairing,
      deviceId: 'phone',
      transport: transport,
    );
  }

  void _publish(Map<String, Object?> message) {
    for (final transport in _transports) {
      transport.receive(message);
    }
  }

  // Uploads.

  final _files = <({String transferId, Map<Object?, Object?> file})>[];
  int _next = 0;

  void _onOffer(Map<String, Object?> offer) {
    if (offer['direction'] != 'phone_to_laptop') return;
    final transferId = offer['transferId']! as String;
    if (!offered.contains(transferId)) {
      offered.add(transferId);
      _next = 0;
      _files
        ..clear()
        ..addAll([
          for (final file in offer['files']! as List)
            (transferId: transferId, file: file as Map<Object?, Object?>),
        ]);
    }
    _accept();
  }

  void _accept() {
    if (_next >= _files.length) return;
    final (:transferId, :file) = _files[_next];
    final fileId = file['fileId']! as String;
    if (_next == rejectFile) {
      _publish({
        'v': 1,
        'kind': 'transfer_file_failed',
        'transferId': transferId,
        'fileId': fileId,
        'code': 'insufficient_storage',
      });
      return;
    }
    final upload = _uploads.putIfAbsent(
      fileId,
      () => BytesBuilder()..add(_content(resumeFrom)),
    );
    _publish({
      'v': 1,
      'kind': 'transfer_accept',
      'transferId': transferId,
      'fileId': fileId,
      'confirmedOffset': upload.length,
      'maxChunkBytes': 1024 * 1024,
    });
  }

  Future<void> _handle(HttpRequest request) async {
    try {
      if (request.method == 'PUT') {
        await _handleUpload(request);
      } else {
        await _handleDownload(request);
      }
    } on Object {
      // The phone hung up; its next request says how it went.
    }
  }

  Future<void> _handleUpload(HttpRequest request) async {
    final [_, _, transferId, fileId] = request.uri.pathSegments;
    final offset = int.parse(request.uri.queryParameters['offset']!);
    final body = await request.fold(BytesBuilder(), (b, c) => b..add(c));
    if (!_firstUpload.isCompleted) _firstUpload.complete();
    await _held?.future;
    if (dropUploadsAt.remove(offset)) {
      (await request.response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    final upload = _uploads[fileId]!;
    if (offset != upload.length) {
      return _reply(request, 409, {
        'code': 'offset_not_confirmed',
        'confirmedOffset': upload.length,
      });
    }
    upload.add(
      await _crypto.decrypt(
        chunk: EncryptedTransferChunk(
          transferId: transferId,
          fileId: fileId,
          offset: offset,
          plaintextBytes: int.parse(
            request.headers.value('x-vidyut-plaintext-bytes')!,
          ),
          nonce: request.headers.value('x-vidyut-nonce')!,
          ciphertext: body.takeBytes(),
        ),
        pairingSecret: _secret,
      ),
    );
    final complete = upload.length == _files[_next].file['size'];
    if (complete) {
      claimedDigests.add(request.headers.value('x-vidyut-sha256') ?? 'none');
      _next += 1;
    }
    await _reply(request, 200, {
      'confirmedOffset': upload.length,
      'complete': complete,
    });
    if (complete) _accept();
  }

  Future<void> _reply(
    HttpRequest request,
    int status,
    Map<String, Object?> body,
  ) async {
    request.response
      ..statusCode = status
      ..headers.contentType = ContentType.json
      ..write(jsonEncode(body));
    await request.response.close();
  }

  // Downloads.

  Uint8List _download = Uint8List(0);
  int _confirmed = 0;
  int finishedDownloads = 0;
  final _downloadFinished = Completer<void>();

  Future<void> get downloadFinished =>
      _downloadFinished.future.timeout(const Duration(seconds: 10));

  void offerDownload(Uint8List bytes) {
    _download = bytes;
    _publish({
      'v': 1,
      'kind': 'transfer_offer',
      'offer': {
        'transferId': 'transfer_1234567890',
        'batchId': 'batch_123456789012',
        'origin': 'laptop',
        'direction': 'laptop_to_phone',
        'createdAtMs': 1753689600000,
        'files': [
          {
            'fileId': 'file_1234567890123',
            'filename': 'download.bin',
            'mime': 'application/octet-stream',
            'size': bytes.length,
            'lastModifiedMs': 1753689500000,
            'sha256': _digest(bytes),
          },
        ],
      },
    });
  }

  Future<void> _handleDownload(HttpRequest request) async {
    final [_, _, transferId, fileId] = request.uri.pathSegments;
    final offset = int.parse(request.uri.queryParameters['offset']!);
    if (offset != _confirmed) {
      return _reply(request, 409, {
        'code': 'offset_not_confirmed',
        'confirmedOffset': _confirmed,
      });
    }
    if (dropDownloadsAt.remove(offset)) {
      (await request.response.detachSocket(writeHeaders: false)).destroy();
      return;
    }
    final slice = _download.sublist(offset, min(offset + 4, _download.length));
    final chunk = await _crypto.encrypt(
      metadata: TransferChunkMetadata(
        transferId: transferId,
        fileId: fileId,
        offset: offset,
        plaintextBytes: slice.length,
      ),
      plaintext: slice,
      pairingSecret: _secret,
    );
    request.response.headers
      ..set('x-vidyut-nonce', chunk.nonce)
      ..set('x-vidyut-offset', '$offset')
      ..set('x-vidyut-plaintext-bytes', '${slice.length}')
      ..set('x-vidyut-eof', '${offset + slice.length == _download.length}');
    request.response.add(chunk.ciphertext);
    await request.response.close();
  }

  Future<void> _onMessage(Map<String, Object?> message) async {
    switch (message['kind']) {
      case 'transfer_offer':
        _onOffer((message['offer']! as Map).cast<String, Object?>());
      case 'transfer_cancel':
        cancels.add(message);
      case 'transfer_progress':
        await Future<void>.delayed(progressDelay);
        _confirmed = message['confirmedOffset']! as int;
      case 'transfer_file_complete' || 'transfer_file_failed':
        finishedDownloads += 1;
        if (!_downloadFinished.isCompleted) _downloadFinished.complete();
    }
  }
}

class _LaptopTransport implements RelayTransport {
  _LaptopTransport(this._laptop) {
    receive({
      'v': 1,
      'kind': 'hello',
      'challenge': 'challenge-bytes',
      'maxPayloadBytes': 4096,
      'features': ['deferred_file_hash'],
    });
  }

  final _Laptop _laptop;
  final _incoming = StreamController<Object?>();
  bool _closed = false;

  void receive(Map<String, Object?> message) {
    if (!_closed) _incoming.add(message);
  }

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  Stream<Object?> get messages => _incoming.stream;

  @override
  void send(Map<String, Object?> message) {
    if (message['kind'] == 'auth') {
      receive({'v': 1, 'kind': 'auth_ok'});
      return;
    }
    unawaited(_laptop._onMessage(message));
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _laptop.openSessions -= 1;
    unawaited(_incoming.close());
  }
}
