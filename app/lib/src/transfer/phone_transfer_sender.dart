import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:vidyut_files/vidyut_files.dart';

import '../pairing/pairing_code.dart';
import '../pairing/pairing_repository.dart';
import '../shared/relay_connection.dart';
import '../shared/transfer_crypto.dart';
import '../shared/transfer_http_auth.dart';
import '../shared/wire.dart';
import 'phone_transfer_hasher.dart';
import 'transfer_chunk_policy.dart';
import 'transfer_history.dart';

part 'phone_transfer_session.dart';
part 'phone_transfer_types.dart';

class PhoneTransferSender {
  PhoneTransferSender({
    required this.pairingRepository,
    required this.connectionFactory,
    required this.history,
    TransferCrypto? crypto,
    Random? random,
    this.chunkBytes = TransferChunkPolicy.preferredBytes,
    this.maximumFileBytes,
    this.networkAllowed,
    this.acceptanceTimeout = const Duration(minutes: 5),
    PhoneTransferSourceReader? sourceReader,
    this.monotonicClock,
    this.wallClock,
    this.onBatchCreated,
    this.onBatchTerminal,
    this.reconnectBackoff = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
  }) : crypto = crypto ?? TransferCrypto(),
       _random = random ?? Random.secure(),
       sourceReader = sourceReader ?? const VidyutFilesSourceReader();

  final PairingRepository pairingRepository;
  final TransferRelayConnectionFactory connectionFactory;
  final TransferHistoryRepository history;
  final TransferCrypto crypto;
  final Random _random;
  final int chunkBytes;
  final Future<int> Function()? maximumFileBytes;
  final Future<bool> Function()? networkAllowed;
  final Duration acceptanceTimeout;
  final PhoneTransferSourceReader sourceReader;
  final MonotonicClock? monotonicClock;
  final MonotonicClock? wallClock;
  final FutureOr<void> Function(PhoneTransferBatch batch)? onBatchCreated;
  final FutureOr<void> Function(PhoneTransferBatch batch)? onBatchTerminal;
  final List<Duration> reconnectBackoff;
  final _progressController =
      StreamController<PhoneTransferProgress>.broadcast();
  final _batchCreatedController =
      StreamController<PhoneTransferBatch>.broadcast();
  late final _snapshotController =
      StreamController<PhoneTransferBatch>.broadcast(
        onListen: () => unawaited(_emitSnapshots()),
      );
  final _preparationTokens = <String, _PreparationToken>{};
  final _preparationRuns = <String, Future<void>>{};
  final _cancelledFiles = <String>{};

  /// The newest state of each batch that is being worked on. History only
  /// holds the durable steps, so it can be behind this.
  final _liveBatches = <String, PhoneTransferBatch>{};
  final _activeTransferCancellations = <String, _ActiveTransferCancellation>{};
  final _lastPreparationPersist = <String, int>{};
  final _lastPreparationPublish = <String, int>{};
  final _timingAnchors = <String, int>{};
  final _defaultMonotonicClock = Stopwatch()..start();
  Future<void>? _resumeRun;
  Future<void> _sendTail = Future<void>.value();
  final _sendPredecessors = <String, Future<void>>{};
  final _sendTurnCompleters = <String, Completer<void>>{};
  final _terminalCallbacksSent = <String>{};

  Stream<PhoneTransferProgress> get progress => _progressController.stream;
  Stream<PhoneTransferBatch> get batchesCreated =>
      _batchCreatedController.stream;
  Stream<PhoneTransferBatch> get snapshots => _snapshotController.stream;

  int _monotonicNow() =>
      monotonicClock?.call() ?? _defaultMonotonicClock.elapsedMilliseconds;

  int _wallNow() => wallClock?.call() ?? DateTime.now().millisecondsSinceEpoch;

  TransferTimingSummary _newTiming(int wallAnchorMs) => TransferTimingSummary(
    wallAnchorMs: wallAnchorMs,
    attempts: [const TransferAttemptTiming(attempt: 0, stages: {})],
  );

  Future<void> _emitSnapshots() async {
    for (final batch in await history.load()) {
      if (_snapshotController.isClosed) return;
      _snapshotController.add(_liveBatches[batch.transferId] ?? batch);
    }
  }

  Future<PhoneTransferBatch?> _currentBatch(String transferId) async =>
      _liveBatches[transferId] ?? await history.loadBatch(transferId);

  bool _batchCancelled(String transferId) =>
      _cancelledFiles.any((key) => key.startsWith('$transferId:'));

  /// Cancelling one file ends the run that owns its batch. A run checks this
  /// before it writes, so it cannot put back the state a cancel just replaced.
  void _throwIfCancelled(String transferId) {
    if (_batchCancelled(transferId)) throw const PreparationCancelled();
  }

  void _updateLive(PhoneTransferBatch batch) {
    if (_liveBatches.containsKey(batch.transferId)) {
      _liveBatches[batch.transferId] = batch;
    }
  }

  /// Writes a step of a running batch that must survive a restart.
  Future<void> _saveRunning(PhoneTransferBatch batch) {
    _throwIfCancelled(batch.transferId);
    _liveBatches[batch.transferId] = batch;
    return history.upsert(batch);
  }

  void _registerSendTurn(String transferId) {
    if (_sendTurnCompleters.containsKey(transferId)) return;
    final completer = Completer<void>();
    _sendPredecessors[transferId] = _sendTail;
    _sendTurnCompleters[transferId] = completer;
    _sendTail = completer.future;
  }

  void _completeSendTurn(String transferId) {
    final completer = _sendTurnCompleters.remove(transferId);
    _sendPredecessors.remove(transferId);
    if (completer != null && !completer.isCompleted) completer.complete();
  }

  /// Requests cancellation without making the Files screen the owner of the
  /// work. The request is durable before the active preparation is invalidated.
  Future<void> cancelFile(String transferId, String fileId) =>
      _cancelFiles(transferId, (file) => file.fileId == fileId);

  Future<void> cancelBatch(String transferId) =>
      _cancelFiles(transferId, (_) => true);

  Future<void> _cancelFiles(
    String transferId,
    bool Function(PhoneTransferFile file) selected,
  ) async {
    final batch = await _currentBatch(transferId);
    if (batch == null) return;
    final cancelling = batch.files
        .where((file) => !_isTerminal(file.status) && selected(file))
        .toList(growable: false);
    if (cancelling.isEmpty) return;
    final fileIds = {for (final file in cancelling) file.fileId};
    final requestedAt = DateTime.now().millisecondsSinceEpoch;
    final requested = batch.copyWith(
      updatedAtMs: requestedAt,
      files: batch.files
          .map(
            (file) => !fileIds.contains(file.fileId)
                ? file
                : file.copyWith(
                    cancellationRequestedAt: requestedAt,
                    status:
                        _activeTransferCancellations.containsKey(
                          '$transferId:${file.fileId}',
                        )
                        ? file.status
                        : PhoneTransferStatus.preparing,
                  ),
          )
          .toList(growable: false),
    );
    _updateLive(requested);
    await history.upsert(requested);
    _publishSnapshot(requested);
    _publishBatch(requested, stage: PhoneTransferProgressStage.cancelling);
    for (final file in cancelling) {
      _cancelledFiles.add('$transferId:${file.fileId}');
      _preparationTokens['${file.fileId}:${file.preparationAttempt}']?.cancel();
    }
    for (final file in cancelling) {
      await _activeTransferCancellations['$transferId:${file.fileId}']
          ?.cancel();
    }
    await _finishCancellation(
      transferId,
      (file) => fileIds.contains(file.fileId),
    );
  }

  Future<void> removeHistory(PhoneTransferBatch batch) async {
    final current = await _currentBatch(batch.transferId);
    if (current == null ||
        current.files.any((file) => !_isTerminal(file.status))) {
      return;
    }
    for (final file in current.files) {
      final reference = file.sourceReference;
      if (reference == null) continue;
      if (reference.ownership == PhoneTransferSourceOwnership.managed ||
          reference.kind == PhoneTransferSourceKind.androidDocumentUri) {
        await sourceReader.release(reference.reference);
      }
    }
    await history.remove(batch.transferId);
  }

  Future<void> clearHistory() async {
    final batches = await history.load();
    for (final batch in batches.where(
      (batch) => batch.files.every((file) => _isTerminal(file.status)),
    )) {
      if (batch.direction == PhoneTransferDirection.sent) {
        for (final file in batch.files) {
          final reference = file.sourceReference;
          if (reference != null &&
              (reference.ownership == PhoneTransferSourceOwnership.managed ||
                  reference.kind ==
                      PhoneTransferSourceKind.androidDocumentUri)) {
            await sourceReader.release(reference.reference);
          }
        }
      }
      await history.remove(batch.transferId);
    }
  }

  /// Marks the selected unfinished files as cancelled. A managed stage and a
  /// document grant stay with the row, so a cancelled file can be retried
  /// until the user removes it.
  Future<void> _finishCancellation(
    String transferId,
    bool Function(PhoneTransferFile file) selected,
  ) async {
    // Read again: a file may have finished while the cancel was on its way.
    final batch = await _currentBatch(transferId);
    if (batch == null) return;
    final cancelled = batch.files
        .where((file) => !_isTerminal(file.status) && selected(file))
        .toSet();
    if (cancelled.isEmpty) return;
    final files = batch.files
        .map(
          (file) => cancelled.contains(file)
              ? file.copyWith(
                  status: PhoneTransferStatus.cancelled,
                  clearPreparationPhase: true,
                  clearCancellationRequestedAt: true,
                )
              : file,
        )
        .toList(growable: false);
    final updated = batch.copyWith(
      files: files,
      status: _deriveBatchStatus(files),
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _updateLive(updated);
    await history.upsert(updated);
    _cleanupTrackingForBatch(updated);
    _publishSnapshot(updated);
    _publishBatch(updated, stage: PhoneTransferProgressStage.failed);
  }

  static bool _isTerminal(PhoneTransferStatus status) =>
      status == PhoneTransferStatus.completed ||
      status == PhoneTransferStatus.completedWithIssues ||
      status == PhoneTransferStatus.failed ||
      status == PhoneTransferStatus.cancelled ||
      status == PhoneTransferStatus.expired;

  /// Reopens durable sources after an isolate/process restart. Native source
  /// sessions are intentionally not reused; each URI or managed stage is
  /// probed again before an unfinished offer resumes.
  Future<void> resumePending() async {
    final existing = _resumeRun;
    if (existing != null) return existing;
    final run = () async {
      final pending =
          (await history.load())
              .where(
                (batch) =>
                    batch.direction == PhoneTransferDirection.sent &&
                    (batch.status == PhoneTransferStatus.preparing ||
                        batch.status == PhoneTransferStatus.queued ||
                        batch.status == PhoneTransferStatus.active),
              )
              .toList(growable: false)
            ..sort((left, right) {
              final created = left.createdAtMs.compareTo(right.createdAtMs);
              return created == 0
                  ? left.transferId.compareTo(right.transferId)
                  : created;
            });
      // Every turn is taken up front, so a file picked while the first of
      // these is still sending queues behind them all.
      for (final batch in pending) {
        _registerSendTurn(batch.transferId);
      }
      for (final stale in pending) {
        // The user may have cancelled or removed it in the meantime.
        final batch = await _currentBatch(stale.transferId);
        if (batch == null || batch.files.every((f) => _isTerminal(f.status))) {
          _completeSendTurn(stale.transferId);
          continue;
        }
        final sources = <PhoneTransferSource>[];
        try {
          for (final file in batch.files) {
            if (_isTerminal(file.status)) continue;
            sources.add(_sourceForFile(file));
          }
          await _schedulePreparation(batch, sources);
        } on Object catch (error) {
          _completeSendTurn(batch.transferId);
          final failed = batch.copyWith(
            status: PhoneTransferStatus.failed,
            files: batch.files
                .map(
                  (file) => _isTerminal(file.status)
                      ? file
                      : file.copyWith(
                          status: PhoneTransferStatus.failed,
                          clearPreparationPhase: true,
                          errorCode: _errorCode(error),
                          errorOrigin: _errorOrigin(error),
                          errorCategory: _errorCategory(error),
                          errorDetail: _errorDetail(error),
                          errorContext: _errorContext(error),
                        ),
                )
                .toList(growable: false),
          );
          await history.upsert(failed);
          _publishSnapshot(failed);
        }
      }
    }();
    _resumeRun = run;
    try {
      await run;
    } finally {
      _resumeRun = null;
    }
  }

  /// Queues any number of files, split into batches the laptop accepts. They
  /// are sent one after another, in order.
  Future<List<PhoneTransferBatch>> enqueueAll(
    List<PhoneTransferSource> sources,
  ) async {
    return [
      for (var start = 0; start < sources.length; start += maxOfferFiles)
        await enqueue(sources.skip(start).take(maxOfferFiles).toList()),
    ];
  }

  Future<PhoneTransferBatch> enqueue(List<PhoneTransferSource> sources) async {
    if (sources.isEmpty) {
      throw const FormatException('Select at least one file.');
    }
    final retainedHistoryUris = await _retainHistorySources(sources);
    final now = _wallNow();
    var batch = PhoneTransferBatch(
      transferId: _id('transfer'),
      batchId: _id('batch'),
      direction: PhoneTransferDirection.sent,
      createdAtMs: now,
      updatedAtMs: now,
      status: PhoneTransferStatus.preparing,
      files: sources
          .map(
            (source) => PhoneTransferFile(
              fileId: _id('file'),
              filename: _safeBasename(source.filename),
              mime: source.mime,
              size: source.size ?? 0,
              lastModifiedMs: source.lastModifiedMs ?? 0,
              lastModifiedKnown: source.lastModifiedMs != null,
              sha256: _unknownSha256,
              status: PhoneTransferStatus.preparing,
              confirmedOffset: 0,
              sourceReference: source.reference,
              sourcePath: source.path,
              preparationPhase: PhoneTransferPreparationPhase.readingSelection,
              preparationStartedAt: now,
              preparationAttempt: 0,
              timing: _newTiming(now),
            ),
          )
          .toList(growable: false),
    );
    for (var index = 0; index < batch.files.length; index++) {
      batch = _markTimingValue(
        batch,
        index,
        TransferTimingStage.pickerCallback,
        end: true,
      );
      batch = _markTimingValue(
        batch,
        index,
        TransferTimingStage.durableQueueCard,
      );
    }
    // Persist before provider metadata, probing, hashing, policy, pairing, or
    // relay work. This is the durable boundary used by restart recovery.
    try {
      await history.upsert(batch);
    } catch (_) {
      for (final uri in retainedHistoryUris) {
        await sourceReader.release(uri);
      }
      rethrow;
    }
    _registerSendTurn(batch.transferId);
    for (var index = 0; index < batch.files.length; index++) {
      batch = _markTimingValue(
        batch,
        index,
        TransferTimingStage.durableQueueCard,
        end: true,
      );
      batch = _markTimingValue(
        batch,
        index,
        TransferTimingStage.firstVisiblePublication,
      );
    }
    _snapshotController.add(batch);
    for (var index = 0; index < batch.files.length; index++) {
      batch = _markTimingValue(
        batch,
        index,
        TransferTimingStage.firstVisiblePublication,
        end: true,
      );
    }
    // Only timing changed since the durable row; the next step writes it.
    _batchCreatedController.add(batch);
    await onBatchCreated?.call(batch);
    unawaited(_schedulePreparation(batch, sources));
    return batch;
  }

  /// Waits for the durable sender-owned run to reach a terminal file state.
  /// Enqueue itself intentionally returns the visible preparing card first.
  Future<PhoneTransferBatch> waitForTerminal(
    String transferId, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    var delay = const Duration(milliseconds: 100);
    while (true) {
      final batch = await history.loadBatch(transferId);
      if (batch == null) {
        throw StateError('Transfer $transferId no longer exists.');
      }
      if (batch.files.isNotEmpty &&
          batch.files.every((file) => _isTerminal(file.status))) {
        return batch;
      }
      if (!DateTime.now().isBefore(deadline)) {
        throw TimeoutException('Timed out waiting for transfer $transferId.');
      }
      await Future<void>.delayed(delay);
      if (delay < const Duration(seconds: 2)) {
        final nextMilliseconds = (delay.inMilliseconds * 2).clamp(100, 2000);
        delay = Duration(milliseconds: nextMilliseconds);
      }
    }
  }

  Future<void> _schedulePreparation(
    PhoneTransferBatch initial,
    List<PhoneTransferSource> sources,
  ) {
    final existing = _preparationRuns[initial.transferId];
    if (existing != null) return existing;
    _liveBatches[initial.transferId] = initial;
    final run = _runPreparation(initial, sources).whenComplete(() {
      _preparationRuns.remove(initial.transferId);
      _liveBatches.remove(initial.transferId);
      _cancelledFiles.removeWhere(
        (key) => key.startsWith('${initial.transferId}:'),
      );
    });
    _preparationRuns[initial.transferId] = run;
    return run;
  }

  Future<void> _runPreparation(
    PhoneTransferBatch initial,
    List<PhoneTransferSource> sources,
  ) async {
    var batch = initial;
    final retainedUris = <String>[];
    final pairingFuture = pairingRepository.load();
    Future<_TransferSession?>? setupFuture;
    AsyncError? setupError;
    _TransferSession? handedOffSession;
    var sending = false;
    try {
      for (final source in sources) {
        if (_isPersistedDocumentSource(source)) {
          await sourceReader.retain(source.uri!);
          retainedUris.add(source.uri!);
        }
      }
      _publishBatch(batch, stage: PhoneTransferProgressStage.preparing);
      final maximum = maximumFileBytes == null
          ? 1024 * 1024 * 1024
          : await maximumFileBytes!();
      if (networkAllowed != null && !await networkAllowed!()) {
        throw StateError(
          'File transfers are disabled on this metered network.',
        );
      }
      final pairingForSetup = await pairingFuture;
      if (pairingForSetup != null) {
        crypto.prepareKey(
          pairingSecret: pairingForSetup.secret,
          transferId: batch.transferId,
        );
        // Hello features decide whether we can skip the pre-offer hash, so
        // the session is opened before source hashing. The offer still waits
        // until every file is prepared.
        setupFuture = _prepareRelaySession(
          pairingFuture,
          onError: (error) => setupError = error,
        );
        handedOffSession = await setupFuture;
        if (setupError case final error?) {
          Error.throwWithStackTrace(error.error, error.stackTrace);
        }
      }
      final deferHash =
          handedOffSession?.connection.supportsDeferredFileHash ?? false;
      final fileIndexes = batch.files
          .asMap()
          .entries
          .where((entry) => !_isTerminal(entry.value.status))
          .map((entry) => entry.key)
          .toList(growable: false);
      var sourceBlocked = false;
      for (var sourceIndex = 0; sourceIndex < sources.length; sourceIndex++) {
        final index = fileIndexes[sourceIndex];
        final file = batch.files[index];
        String? uncommittedStage;
        if (_cancelledFiles.contains('${batch.transferId}:${file.fileId}')) {
          throw const PreparationCancelled();
        }
        final token = _PreparationToken();
        final key = '${file.fileId}:${file.preparationAttempt}';
        _preparationTokens[key] = token;
        try {
          batch = await _updatePreparationPhase(
            batch,
            PhoneTransferPreparationPhase.readingSelection,
            index: index,
            token: token,
          );
          final prepared = await _prepareSource(
            sources[sourceIndex],
            maximum,
            token: token,
            deferHash: deferHash,
            onPhase: (phase, bytes, total) async {
              batch = await _updatePreparationProgress(
                batch,
                index,
                phase: phase,
                preparedBytes: bytes,
                preparationTotalBytes: total,
                token: token,
              );
            },
            onTiming: (stage, end) async {
              batch = _markTimingValue(batch, index, stage, end: end);
            },
          );
          uncommittedStage =
              prepared.reference?.ownership ==
                  PhoneTransferSourceOwnership.managed
              ? prepared.reference!.reference
              : null;
          token.check();
          batch = await _updatePreparationPhase(
            batch,
            PhoneTransferPreparationPhase.policyCheck,
            index: index,
            token: token,
          );
          token.check();
          batch = await _replaceFile(
            batch,
            index,
            batch.files[index].copyWith(
              filename: _safeBasename(prepared.filename),
              mime: prepared.mime,
              size: prepared.size,
              lastModifiedMs: prepared.lastModifiedMs,
              lastModifiedKnown: prepared.lastModifiedKnown,
              sha256: prepared.sha256,
              status: PhoneTransferStatus.queued,
              sourceReference: prepared.reference,
              clearPreparationPhase: true,
              preparedBytes: prepared.size,
              preparationTotalBytes: prepared.size,
            ),
            // A stage must be recorded before the grant it replaces is given
            // up. Everything else is prepared again after a restart.
            persist: uncommittedStage != null,
            publish: true,
          );
          if (uncommittedStage != null) {
            if (_isPersistedDocumentSource(sources[sourceIndex])) {
              try {
                await sourceReader.release(sources[sourceIndex].uri!);
              } catch (_) {
                // The staged reference is durable; original grant cleanup is
                // best effort and must not fail the prepared transfer.
              }
            }
            uncommittedStage = null;
          }
        } on Object catch (error) {
          if (_errorCode(error) != 'source_unavailable') {
            rethrow;
          }
          sourceBlocked = true;
          batch = await _replaceFile(
            batch,
            index,
            file.copyWith(
              status: PhoneTransferStatus.waitingForSource,
              clearPreparationPhase: true,
              errorCode: 'source_unavailable',
              errorOrigin: 'local',
              errorCategory: 'source_access',
              errorDetail: _errorDetail(error),
            ),
          );
        } finally {
          if (uncommittedStage != null) {
            await _discardSourceBestEffort(uncommittedStage);
          }
          _preparationTokens.remove(key);
        }
      }
      if (sourceBlocked) {
        await pairingFuture;
        batch = batch.copyWith(
          status: PhoneTransferStatus.waitingForSource,
          updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
        await _saveRunning(batch);
        _publishBatch(
          batch,
          stage: PhoneTransferProgressStage.waitingForSource,
        );
        return;
      }
      batch = batch.copyWith(
        status: PhoneTransferStatus.queued,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      await _saveRunning(batch);
      final pairing = pairingForSetup ?? await pairingFuture;
      if (pairing == null) {
        throw StateError('Pair with a laptop before sending files.');
      }
      if (setupError case final error?) {
        Error.throwWithStackTrace(error.error, error.stackTrace);
      }
      final predecessor = _sendPredecessors[initial.transferId];
      if (predecessor != null) await predecessor;
      _throwIfCancelled(batch.transferId);
      sending = true;
      await _send(pairing, batch, preparedSession: handedOffSession);
    } on PreparationCancelled {
      await _finishCancellation(batch.transferId, (_) => true);
    } on Object catch (error) {
      // [_send] recorded the failure on its own, newer copy of the batch.
      // Writing this one would mark files it had completed as failed.
      if (sending) return;
      batch = batch.copyWith(
        status: PhoneTransferStatus.failed,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        files: batch.files
            .map(
              (file) => _isTerminal(file.status)
                  ? file
                  : file.copyWith(
                      status: PhoneTransferStatus.failed,
                      clearPreparationPhase: true,
                      errorCode: _errorCode(error),
                      errorOrigin: _errorOrigin(error),
                      errorCategory: _errorCategory(error),
                      errorDetail: _errorDetail(error),
                      errorContext: _errorContext(error),
                    ),
            )
            .toList(growable: false),
      );
      _updateLive(batch);
      await history.upsert(batch);
      _cleanupTrackingForBatch(batch);
      _publishSnapshot(batch);
      _publishBatch(batch, stage: PhoneTransferProgressStage.failed);
    } finally {
      // [_send] closes the session it was given. Without a send, nobody has.
      if (!sending) {
        try {
          await (await setupFuture)?.close();
        } catch (_) {
          // The preparation error already owns the durable failure state.
        }
      }
      if (setupFuture == null) {
        try {
          await pairingFuture;
        } catch (_) {
          // The preparation error already owns the durable failure state.
        }
      }
      for (final uri in retainedUris) {
        await sourceReader.release(uri);
      }
      _completeSendTurn(initial.transferId);
    }
  }

  bool _isPersistedDocumentSource(PhoneTransferSource source) =>
      source.uri != null &&
      source.persisted &&
      source.reference.kind == PhoneTransferSourceKind.androidDocumentUri;

  Future<List<String>> _retainHistorySources(
    List<PhoneTransferSource> sources,
  ) async {
    final historyOwned = <String>[];
    try {
      for (final source in sources) {
        if (_isPersistedDocumentSource(source)) {
          if (!source.grantAlreadyRetained) {
            await sourceReader.retain(source.uri!);
          }
          historyOwned.add(source.uri!);
        }
      }
      return historyOwned;
    } catch (_) {
      for (final uri in historyOwned) {
        await sourceReader.release(uri);
      }
      rethrow;
    }
  }

  Future<_TransferSession?> _prepareRelaySession(
    Future<PairingCode?> pairingFuture, {
    required void Function(AsyncError error) onError,
  }) async {
    try {
      final pairing = await pairingFuture;
      if (pairing == null) {
        throw StateError('Pair with a laptop before sending files.');
      }
      return await _connectSession(pairing);
    } on Object catch (error, stackTrace) {
      onError(AsyncError(error, stackTrace));
      return null;
    }
  }

  Future<
    ({
      int size,
      int lastModifiedMs,
      bool lastModifiedKnown,
      String filename,
      String mime,
      String sha256,
      PhoneTransferSourceReference? reference,
    })
  >
  _prepareSource(
    PhoneTransferSource source,
    int maxBytes, {
    required _PreparationToken token,
    required bool deferHash,
    required Future<void> Function(
      PhoneTransferPreparationPhase phase,
      int bytes,
      int? total,
    )
    onPhase,
    required Future<void> Function(String stage, bool end) onTiming,
  }) async {
    if (source.path case final path?) {
      final file = File(path);
      await onTiming(TransferTimingStage.sourceOpenProbe, false);
      late final FileStat info;
      try {
        info = await file.stat();
      } finally {
        await onTiming(TransferTimingStage.sourceOpenProbe, true);
      }
      token.check();
      if (info.type != FileSystemEntityType.file) {
        throw FormatException('Only regular files can be sent: $path');
      }
      if (info.size > maxBytes) {
        throw FormatException(
          '${source.filename} exceeds the configured maximum file size.',
        );
      }
      if (deferHash) {
        return (
          size: info.size,
          lastModifiedMs: info.modified.millisecondsSinceEpoch,
          lastModifiedKnown: true,
          filename: source.filename,
          mime: source.mime,
          sha256: _unknownSha256,
          reference: null,
        );
      }
      await onPhase(PhoneTransferPreparationPhase.hashing, 0, info.size);
      await onTiming(TransferTimingStage.sourceHash, false);
      late final String digest;
      try {
        digest = await _hashFile(
          file,
          info.size,
          token: token,
          onBytes: (bytes) =>
              onPhase(PhoneTransferPreparationPhase.hashing, bytes, info.size),
        );
      } finally {
        await onTiming(TransferTimingStage.sourceHash, true);
      }
      return (
        size: info.size,
        lastModifiedMs: info.modified.millisecondsSinceEpoch,
        lastModifiedKnown: true,
        filename: source.filename,
        mime: source.mime,
        sha256: digest,
        reference: null,
      );
    }
    final uri = source.uri!;
    token.check();
    await onTiming(TransferTimingStage.sourceOpenProbe, false);
    late final VidyutSourceProbe probe;
    try {
      probe = await sourceReader.probe(uri);
    } finally {
      await onTiming(TransferTimingStage.sourceOpenProbe, true);
    }
    token.check();
    if (source.kind != PhoneTransferSourceKind.managedStage &&
        (!source.persisted ||
            !probe.seekable ||
            !probe.sizeKnown ||
            probe.size < 0)) {
      await onPhase(PhoneTransferPreparationPhase.staging, 0, null);
      await onTiming(TransferTimingStage.fallbackStage, false);
      final operationId = _id('stage');
      token.registerOperationCancellation(
        operationId,
        sourceReader.cancelStage,
      );
      String? stagedReference;
      try {
        try {
          final staged = await sourceReader.stage(
            uri,
            maximumBytes: maxBytes,
            operationId: operationId,
          );
          stagedReference = staged.reference;
          token.check();
          await onPhase(
            PhoneTransferPreparationPhase.staging,
            staged.size,
            staged.size,
          );
          return (
            size: staged.size,
            lastModifiedMs: staged.lastModifiedMs ?? source.lastModifiedMs ?? 0,
            lastModifiedKnown:
                staged.lastModifiedMs != null || source.lastModifiedMs != null,
            filename: probe.filename ?? source.filename,
            mime: probe.mime ?? source.mime,
            sha256: staged.sha256,
            reference: PhoneTransferSourceReference(
              kind: PhoneTransferSourceKind.managedStage,
              reference: staged.reference,
              ownership: PhoneTransferSourceOwnership.managed,
            ),
          );
        } finally {
          await onTiming(TransferTimingStage.fallbackStage, true);
        }
      } catch (_) {
        if (stagedReference != null) {
          await _discardSourceBestEffort(stagedReference);
        }
        token.check();
        rethrow;
      }
    }
    if (probe.size > maxBytes) {
      throw FormatException(
        '${source.filename} exceeds the configured maximum file size.',
      );
    }
    if (deferHash) {
      return (
        size: probe.size,
        lastModifiedMs: source.lastModifiedMs ?? 0,
        lastModifiedKnown: source.lastModifiedMs != null,
        filename: probe.filename ?? source.filename,
        mime: probe.mime ?? source.mime,
        sha256: _unknownSha256,
        reference: source.kind == PhoneTransferSourceKind.managedStage
            ? source.reference
            : null,
      );
    }
    await onPhase(PhoneTransferPreparationPhase.hashing, 0, probe.size);
    token.check();
    await onTiming(TransferTimingStage.sourceHash, false);
    late final String digest;
    final PhoneTransferCancellableSourceReader? cancellableReader =
        sourceReader is PhoneTransferCancellableSourceReader
        ? sourceReader as PhoneTransferCancellableSourceReader
        : null;
    final operationId = _id('hash');
    if (cancellableReader != null) {
      token.registerOperationCancellation(
        operationId,
        cancellableReader.cancelHash,
      );
    }
    try {
      digest = cancellableReader == null
          ? await sourceReader.hashSha256(uri)
          : await cancellableReader.hashSha256Cancellable(
              uri,
              operationId: operationId,
            );
    } finally {
      await onTiming(TransferTimingStage.sourceHash, true);
    }
    token.check();
    await onPhase(
      PhoneTransferPreparationPhase.hashing,
      probe.size,
      probe.size,
    );
    return (
      size: probe.size,
      lastModifiedMs: source.lastModifiedMs ?? 0,
      lastModifiedKnown: source.lastModifiedMs != null,
      filename: probe.filename ?? source.filename,
      mime: probe.mime ?? source.mime,
      sha256: digest,
      reference: source.kind == PhoneTransferSourceKind.managedStage
          ? source.reference
          : null,
    );
  }

  Future<PhoneTransferBatch> _updatePreparationPhase(
    PhoneTransferBatch batch,
    PhoneTransferPreparationPhase phase, {
    int? index,
    _PreparationToken? token,
  }) async {
    token?.check();
    if (index == null) {
      final files = batch.files
          .map(
            (file) => file.status == PhoneTransferStatus.preparing
                ? file.copyWith(
                    preparationPhase: phase,
                    preparedBytes: 0,
                    preparationStartedAt:
                        file.preparationStartedAt ?? batch.createdAtMs,
                  )
                : file,
          )
          .toList(growable: false);
      final updated = batch.copyWith(files: files);
      await _saveRunning(updated);
      _publishBatch(updated, stage: _progressStageForPhase(phase));
      return updated;
    }
    final file = batch.files[index];
    final updated = await _replaceFile(
      batch,
      index,
      file.copyWith(
        preparationPhase: phase,
        preparedBytes: 0,
        preparationStartedAt: file.preparationStartedAt ?? batch.createdAtMs,
      ),
      persist: false,
      publish: true,
    );
    _publishBatch(
      updated,
      stage: _progressStageForPhase(phase),
      currentFileIndex: index,
      currentFilename: file.filename,
    );
    return updated;
  }

  Future<PhoneTransferBatch> _updatePreparationProgress(
    PhoneTransferBatch batch,
    int index, {
    required PhoneTransferPreparationPhase phase,
    required int preparedBytes,
    required int? preparationTotalBytes,
    required _PreparationToken token,
  }) async {
    token.check();
    final file = batch.files[index];
    final safeBytes = preparedBytes < file.preparedBytes
        ? file.preparedBytes
        : preparedBytes;
    final now = DateTime.now().millisecondsSinceEpoch;
    final key = '${file.fileId}:${file.preparationAttempt}';
    final phaseChanged = file.preparationPhase != phase;
    final finished = safeBytes == preparationTotalBytes;
    // Preparation starts over after a restart, so this only keeps the row
    // roughly current for a file that takes a while.
    final shouldPersist =
        now - _lastPreparationPersist.putIfAbsent(key, () => now) >= 1000;
    final updated = await _replaceFile(
      batch,
      index,
      file.copyWith(
        preparationPhase: phase,
        preparedBytes: safeBytes,
        preparationTotalBytes: preparationTotalBytes,
        preparationStartedAt: file.preparationStartedAt ?? batch.createdAtMs,
      ),
      persist: shouldPersist,
      publish: shouldPersist || phaseChanged || finished,
    );
    if (shouldPersist) _lastPreparationPersist[key] = now;
    if (now - (_lastPreparationPublish[key] ?? 0) >= 100 ||
        finished ||
        phaseChanged) {
      _lastPreparationPublish[key] = now;
      _publishBatch(
        updated,
        stage: _progressStageForPhase(phase),
        currentFileIndex: index,
        currentFilename: file.filename,
      );
    }
    return updated;
  }

  PhoneTransferProgressStage _progressStageForPhase(
    PhoneTransferPreparationPhase phase,
  ) => switch (phase) {
    PhoneTransferPreparationPhase.readingSelection =>
      PhoneTransferProgressStage.readingSelection,
    PhoneTransferPreparationPhase.staging => PhoneTransferProgressStage.staging,
    PhoneTransferPreparationPhase.hashing => PhoneTransferProgressStage.hashing,
    PhoneTransferPreparationPhase.policyCheck =>
      PhoneTransferProgressStage.policyCheck,
    PhoneTransferPreparationPhase.connecting =>
      PhoneTransferProgressStage.connecting,
  };

  PhoneTransferStatus _deriveBatchStatus(List<PhoneTransferFile> files) {
    if (files.any((file) => file.status == PhoneTransferStatus.active)) {
      return PhoneTransferStatus.active;
    }
    if (files.any((file) => file.status == PhoneTransferStatus.preparing)) {
      return PhoneTransferStatus.preparing;
    }
    if (files.any(
      (file) => file.status == PhoneTransferStatus.waitingForSource,
    )) {
      return PhoneTransferStatus.waitingForSource;
    }
    if (files.any((file) => file.status == PhoneTransferStatus.queued)) {
      return PhoneTransferStatus.queued;
    }
    if (files.every((file) => file.status == PhoneTransferStatus.completed)) {
      return PhoneTransferStatus.completed;
    }
    if (files.any((file) => file.status == PhoneTransferStatus.completed)) {
      return PhoneTransferStatus.completedWithIssues;
    }
    if (files.every((file) => file.status == PhoneTransferStatus.cancelled)) {
      return PhoneTransferStatus.cancelled;
    }
    return PhoneTransferStatus.failed;
  }

  PhoneTransferSource _sourceForFile(PhoneTransferFile file) {
    final reference = file.sourceReference;
    final destination = file.destinationPath;
    final destinationUri = destination == null
        ? null
        : Uri.tryParse(destination);
    if (destinationUri?.scheme == 'content') {
      return PhoneTransferSource(
        uri: destination,
        filename: file.filename,
        mime: file.mime,
        size: file.size,
        lastModifiedMs: file.lastModifiedKnown ? file.lastModifiedMs : null,
        kind: PhoneTransferSourceKind.androidDocumentUri,
        // Received destinations are published into MediaStore or a configured
        // document tree, so the app owns durable read access. Marking them
        // persisted keeps the URI on the completed row instead of staging it.
        persisted: true,
      );
    }
    if (destination != null) {
      _ensureReadableFilesystemSource(destination, file.filename);
      return PhoneTransferSource(
        path: destination,
        filename: file.filename,
        mime: file.mime,
        size: file.size,
        lastModifiedMs: file.lastModifiedKnown ? file.lastModifiedMs : null,
        kind: PhoneTransferSourceKind.externalPath,
      );
    }
    final path =
        file.sourcePath ??
        (reference?.kind == PhoneTransferSourceKind.externalPath
            ? reference?.reference
            : null);
    final uri =
        reference?.kind == PhoneTransferSourceKind.androidDocumentUri ||
            reference?.kind == PhoneTransferSourceKind.managedStage
        ? reference?.reference
        : null;
    if (path == null && uri == null) {
      throw StateError('${file.filename} is no longer available.');
    }
    if (path != null && uri == null) {
      _ensureReadableFilesystemSource(path, file.filename);
    }
    return PhoneTransferSource(
      path: path,
      uri: uri,
      filename: file.filename,
      mime: file.mime,
      size: file.size,
      lastModifiedMs: file.lastModifiedKnown ? file.lastModifiedMs : null,
      persisted:
          reference?.kind == PhoneTransferSourceKind.androidDocumentUri &&
          reference?.persisted == true,
      kind: reference?.kind,
      ownership: reference?.ownership ?? PhoneTransferSourceOwnership.external,
    );
  }

  void _ensureReadableFilesystemSource(String path, String filename) {
    try {
      final handle = File(path).openSync(mode: FileMode.read);
      handle.closeSync();
    } on FileSystemException {
      throw StateError('$filename is no longer available.');
    }
  }

  Future<PhoneTransferBatch> retry(PhoneTransferBatch batch) async {
    final retryable = batch.files
        .where(
          (file) =>
              !_isTerminal(file.status) ||
              file.status == PhoneTransferStatus.failed ||
              file.status == PhoneTransferStatus.cancelled,
        )
        .toList(growable: false);
    // A missing source has to fail here. Past this point it would leave a row
    // that prepares forever and a send turn that blocks every later batch.
    final sources = retryable.map(_sourceForFile).toList(growable: false);
    final now = DateTime.now().millisecondsSinceEpoch;
    final reset = batch.copyWith(
      status: PhoneTransferStatus.preparing,
      updatedAtMs: now,
      files: batch.files
          .map(
            (file) => retryable.contains(file)
                ? file.copyWith(
                    status: PhoneTransferStatus.preparing,
                    confirmedOffset: 0,
                    clearError: true,
                    preparationPhase:
                        PhoneTransferPreparationPhase.readingSelection,
                    preparedBytes: 0,
                    clearPreparationTotalBytes: true,
                    preparationStartedAt: now,
                    preparationAttempt: file.preparationAttempt + 1,
                    clearCancellationRequestedAt: true,
                  )
                : file,
          )
          .toList(),
    );
    _updateLive(reset);
    await history.upsert(reset);
    _registerSendTurn(reset.transferId);
    _cancelledFiles.removeWhere(
      (key) => key.startsWith('${reset.transferId}:'),
    );
    unawaited(_schedulePreparation(reset, sources));
    return reset;
  }

  /// Creates a fresh batch from a completed file's history-owned source.
  /// Revoked document sources and deleted destinations fail clearly during
  /// enqueue.
  Future<PhoneTransferBatch> sendAgain(PhoneTransferFile file) {
    return enqueue([_sourceForFile(file)]);
  }

  bool canSendAgain(PhoneTransferFile file) {
    try {
      _sourceForFile(file);
      return true;
    } on StateError {
      return false;
    }
  }

  Future<PhoneTransferBatch> _send(
    PairingCode pairing,
    PhoneTransferBatch initial, {
    _TransferSession? preparedSession,
  }) async {
    var batch = initial.copyWith(
      status: PhoneTransferStatus.active,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      files: [
        for (final (index, file) in initial.files.indexed)
          index == 0 && file.status != PhoneTransferStatus.completed
              ? file.copyWith(
                  status: PhoneTransferStatus.active,
                  preparationPhase: PhoneTransferPreparationPhase.connecting,
                  preparedBytes: 0,
                  preparationStartedAt:
                      file.preparationStartedAt ?? initial.createdAtMs,
                )
              : file,
      ],
    );
    _TransferSession? session = preparedSession;
    final stopwatch = Stopwatch();
    var offered = false;
    _TransferSession? cancelledOn;
    var lastPublishedMs = 0;

    // Without this the laptop keeps the batch's next file active, and its
    // queue moves nothing else in either direction.
    void cancelOnLaptop() {
      final current = session;
      if (!offered || current == null || identical(cancelledOn, current)) {
        return;
      }
      cancelledOn = current;
      _cancelBatchOnLaptop(current, batch.transferId);
    }

    try {
      await _saveRunning(batch);
      _publishSnapshot(batch);
      _publishBatch(
        batch,
        stage: PhoneTransferProgressStage.connecting,
        currentFileIndex: 0,
        currentFilename: batch.files.first.filename,
      );
      for (var index = 0; index < batch.files.length; index++) {
        batch = _markTimingValue(batch, index, TransferTimingStage.offerSent);
      }
      final openedSession =
          preparedSession ?? await _openSession(pairing, batch);
      session = openedSession;
      var activeSession = openedSession;
      if (preparedSession != null) {
        _sendOffer(openedSession, batch);
      }
      offered = true;
      for (var index = 0; index < batch.files.length; index++) {
        batch = _markTimingValue(
          batch,
          index,
          TransferTimingStage.offerSent,
          end: true,
          wallEventMs: _wallNow(),
        );
      }

      for (var index = 0; index < batch.files.length; index++) {
        var transferFile = batch.files[index];
        if (transferFile.status == PhoneTransferStatus.completed) continue;
        _throwIfCancelled(batch.transferId);
        if (transferFile.status != PhoneTransferStatus.active) {
          transferFile = transferFile.copyWith(
            status: PhoneTransferStatus.active,
            preparationPhase: PhoneTransferPreparationPhase.connecting,
            preparedBytes: 0,
            preparationStartedAt:
                transferFile.preparationStartedAt ?? batch.createdAtMs,
          );
          batch = await _replaceFile(
            batch,
            index,
            transferFile,
            persist: false,
            publish: true,
          );
        }
        final cancellationKey = '${batch.transferId}:${transferFile.fileId}';
        // Cancelling one file ends the whole attempt, so the laptop is told
        // about the whole batch and not only the file on the wire.
        final cancellation = _ActiveTransferCancellation(
          sendCancel: () async {
            cancelOnLaptop();
            await session?.close();
          },
        );
        _activeTransferCancellations[cancellationKey] = cancellation;
        _publishBatch(
          batch,
          stage: PhoneTransferProgressStage.waitingForLaptop,
          currentFileIndex: index,
          currentFilename: transferFile.filename,
        );
        if (transferFile.preparationPhase != null) {
          transferFile = transferFile.copyWith(clearPreparationPhase: true);
          batch = await _replaceFile(
            batch,
            index,
            transferFile,
            persist: false,
          );
        }
        batch = _markTimingValue(
          batch,
          index,
          TransferTimingStage.acceptReceived,
        );
        late _AcceptedSession acceptedSession;
        try {
          acceptedSession = await _acceptWithReconnect(
            pairing: pairing,
            batch: batch,
            transferFile: transferFile,
            currentSession: activeSession,
            timeout: acceptanceTimeout,
          );
        } finally {
          batch = _markTimingValue(
            batch,
            index,
            TransferTimingStage.acceptReceived,
            end: true,
            wallEventMs: _wallNow(),
          );
        }
        transferFile = batch.files[index];
        session = acceptedSession.session;
        activeSession = acceptedSession.session;
        _throwIfCancelled(batch.transferId);
        var accepted = acceptedSession.accepted;
        if (!stopwatch.isRunning) stopwatch.start();
        var applied = await _applyAcceptance(
          batch: batch,
          index: index,
          transferFile: transferFile,
          accepted: accepted,
          stopwatch: stopwatch,
        );
        batch = applied.batch;
        transferFile = applied.transferFile;
        var offset = applied.offset;
        var effectiveChunkBytes = applied.effectiveChunkBytes;
        var lastPersistedOffset = offset;
        var remainingPutRetries = reconnectBackoff.length;
        var firstPayloadMarked = false;
        var lastPayloadMarked = false;

        if (!accepted.complete) {
          final sourcePath =
              transferFile.sourcePath ??
              (transferFile.sourceReference?.kind ==
                      PhoneTransferSourceKind.externalPath
                  ? transferFile.sourceReference?.reference
                  : null);
          final sourceUri =
              transferFile.sourceReference?.kind ==
                      PhoneTransferSourceKind.androidDocumentUri ||
                  transferFile.sourceReference?.kind ==
                      PhoneTransferSourceKind.managedStage
              ? transferFile.sourceReference?.reference
              : null;
          if (sourcePath == null && sourceUri == null) {
            throw StateError('Source file is unavailable.');
          }
          final source = sourceUri != null || sourcePath == null
              ? null
              : await File(sourcePath).open();
          final transferId = batch.transferId;
          final fileId = transferFile.fileId;
          final fileSize = transferFile.size;
          Future<List<int>> readSource(int at, int count) async {
            if (count == 0) return const [];
            final List<int> bytes;
            if (sourceUri != null) {
              bytes = await sourceReader.readAt(
                sourceUri,
                offset: at,
                length: count,
              );
            } else {
              await source!.setPosition(at);
              bytes = await source.read(count);
            }
            if (bytes.length != count) {
              throw StateError('Source file changed during transfer.');
            }
            return bytes;
          }

          final deferredHash = transferFile.sha256 == _unknownSha256;
          final digest = deferredHash
              ? _SourceDigest(fileSize: fileSize, read: readSource)
              : null;
          Future<_PreparedChunk> prepareChunk(int at, int count) async {
            // Catches up on bytes the laptop already has. It shares the open
            // source with the read below, so it has to come first.
            await digest?.catchUpTo(at);
            final plaintext = await readSource(at, count);
            final hashing = digest?.add(at, plaintext) ?? Future<void>.value();
            // Awaited below; this only covers encryption failing first.
            hashing.ignore();
            final encrypted = await crypto.encrypt(
              metadata: TransferChunkMetadata(
                transferId: transferId,
                fileId: fileId,
                offset: at,
                plaintextBytes: count,
              ),
              plaintext: plaintext,
              pairingSecret: pairing.secret,
            );
            await hashing;
            return _PreparedChunk(
              encrypted: encrypted,
              sha256: at + count == fileSize ? await digest?.finish() : null,
            );
          }

          // The next chunk is read, hashed and encrypted while the current one
          // is on the wire, so the network is not idle during that work.
          Future<_PreparedChunk>? nextChunk;
          var nextOffset = -1;
          var nextCount = -1;
          Future<void> dropNextChunk() async {
            final pending = nextChunk;
            nextChunk = null;
            if (pending != null) {
              await pending.then<void>((_) {}, onError: (Object _) {});
            }
          }

          try {
            while (!accepted.complete &&
                (offset < transferFile.size || transferFile.size == 0)) {
              final remaining = transferFile.size - offset;
              final count = transferFile.size == 0
                  ? 0
                  : min(effectiveChunkBytes, remaining);
              final _PreparedChunk prepared;
              final pending = nextChunk;
              if (pending != null &&
                  nextOffset == offset &&
                  nextCount == count) {
                nextChunk = null;
                prepared = await pending;
              } else {
                await dropNextChunk();
                prepared = await prepareChunk(offset, count);
              }
              final encrypted = prepared.encrypted;
              final plaintextLength = encrypted.plaintextBytes;
              final following = offset + plaintextLength;
              if (following < fileSize) {
                nextOffset = following;
                nextCount = min(effectiveChunkBytes, fileSize - following);
                final prefetch = prepareChunk(nextOffset, nextCount);
                // Errors surface when the chunk is used; a dropped one is moot.
                unawaited(prefetch.then<void>((_) {}, onError: (Object _) {}));
                nextChunk = prefetch;
              }
              if (!firstPayloadMarked) {
                batch = _markTimingValue(
                  batch,
                  index,
                  TransferTimingStage.firstPayloadByte,
                );
                firstPayloadMarked = true;
              }
              if (offset + plaintextLength == transferFile.size &&
                  !lastPayloadMarked) {
                batch = _markTimingValue(
                  batch,
                  index,
                  TransferTimingStage.lastPayloadByte,
                );
                lastPayloadMarked = true;
              }
              _ChunkResult result;
              try {
                result = await _putChunk(
                  pairing: pairing,
                  chunk: encrypted,
                  client: activeSession.client,
                  sha256: prepared.sha256,
                  fileBytes: following == fileSize ? fileSize : 0,
                );
              } catch (error) {
                if (error case _TransferOffsetConflict(
                  :final confirmedOffset,
                )) {
                  if (confirmedOffset < 0 ||
                      confirmedOffset > transferFile.size) {
                    throw const FormatException(
                      'Laptop returned an invalid resume offset.',
                    );
                  }
                  if (confirmedOffset <= offset) {
                    throw StateError(
                      'Laptop returned a non-advancing resume offset.',
                    );
                  }
                  if (confirmedOffset == transferFile.size) {
                    acceptedSession = await _acceptWithReconnect(
                      pairing: pairing,
                      batch: batch,
                      transferFile: transferFile,
                      currentSession: activeSession,
                      timeout: acceptanceTimeout,
                      terminalOnly: true,
                    );
                    session = acceptedSession.session;
                    activeSession = acceptedSession.session;
                    accepted = acceptedSession.accepted;
                    applied = await _applyAcceptance(
                      batch: batch,
                      index: index,
                      transferFile: transferFile,
                      accepted: accepted,
                      stopwatch: stopwatch,
                    );
                    batch = applied.batch;
                    transferFile = applied.transferFile;
                    offset = applied.offset;
                    effectiveChunkBytes = applied.effectiveChunkBytes;
                    lastPersistedOffset = offset;
                    remainingPutRetries = reconnectBackoff.length;
                    continue;
                  }
                  accepted = _AcceptedTransfer(
                    confirmedOffset: confirmedOffset,
                    maxChunkBytes: effectiveChunkBytes,
                    complete: false,
                  );
                  applied = await _applyAcceptance(
                    batch: batch,
                    index: index,
                    transferFile: transferFile,
                    accepted: accepted,
                    stopwatch: stopwatch,
                  );
                  batch = applied.batch;
                  transferFile = applied.transferFile;
                  offset = applied.offset;
                  effectiveChunkBytes = applied.effectiveChunkBytes;
                  lastPersistedOffset = offset;
                  remainingPutRetries = reconnectBackoff.length;
                  continue;
                }
                if (!_isTransientTransferError(error) ||
                    reconnectBackoff.isEmpty ||
                    remainingPutRetries <= 0) {
                  rethrow;
                }
                remainingPutRetries -= 1;
                _publishBatch(
                  batch,
                  stage: PhoneTransferProgressStage.connecting,
                  currentFileIndex: index,
                  currentFilename: transferFile.filename,
                );
                acceptedSession = await _acceptWithReconnect(
                  pairing: pairing,
                  batch: batch,
                  transferFile: transferFile,
                  currentSession: activeSession,
                  timeout: const Duration(seconds: 15),
                  forceReconnect: true,
                  cause: error,
                );
                session = acceptedSession.session;
                activeSession = acceptedSession.session;
                accepted = acceptedSession.accepted;
                final previousOffset = offset;
                applied = await _applyAcceptance(
                  batch: batch,
                  index: index,
                  transferFile: transferFile,
                  accepted: accepted,
                  stopwatch: stopwatch,
                );
                batch = applied.batch;
                transferFile = applied.transferFile;
                offset = applied.offset;
                effectiveChunkBytes = applied.effectiveChunkBytes;
                lastPersistedOffset = offset;
                if (offset > previousOffset) {
                  remainingPutRetries = reconnectBackoff.length;
                }
                continue;
              }
              if (firstPayloadMarked) {
                batch = _markTimingValue(
                  batch,
                  index,
                  TransferTimingStage.firstPayloadByte,
                  end: true,
                );
              }
              if (result.complete && lastPayloadMarked) {
                batch = _markTimingValue(
                  batch,
                  index,
                  TransferTimingStage.lastPayloadByte,
                  end: true,
                );
              }
              if (result.confirmedOffset > transferFile.size ||
                  result.confirmedOffset > offset + plaintextLength ||
                  (result.complete &&
                      result.confirmedOffset != transferFile.size)) {
                throw StateError('Laptop returned invalid transfer progress.');
              }
              if (result.confirmedOffset <= offset && !result.complete) {
                throw StateError('Laptop did not advance transfer progress.');
              }
              offset = result.confirmedOffset;
              remainingPutRetries = reconnectBackoff.length;
              // From the batch, which also holds the timing marked above.
              transferFile = batch.files[index].copyWith(
                confirmedOffset: offset,
                sha256: prepared.sha256 ?? transferFile.sha256,
              );
              // A finished file is written once, as completed, just below.
              final shouldPersist =
                  !result.complete &&
                  (offset == transferFile.size ||
                      offset - lastPersistedOffset >= 4 * 1024 * 1024);
              batch = await _replaceFile(
                batch,
                index,
                transferFile,
                persist: shouldPersist,
              );
              if (shouldPersist) lastPersistedOffset = offset;
              // The Files screen rebuilds on each of these, so they are paced
              // by what an eye can follow and not by the network.
              final sinceStart = stopwatch.elapsedMilliseconds;
              if (!result.complete &&
                  (lastPublishedMs == 0 ||
                      sinceStart - lastPublishedMs >= 100)) {
                lastPublishedMs = max(1, sinceStart);
                _publishBatch(
                  batch,
                  stage: PhoneTransferProgressStage.transferring,
                  currentFileIndex: index,
                  currentFilename: transferFile.filename,
                  bytesPerSecond: _bytesPerSecond(batch, stopwatch),
                );
              }
              if (result.complete) break;
            }
          } finally {
            await dropNextChunk();
            digest?.dispose();
            await source?.close();
          }
        } else {
          final completedDigest = accepted.sha256;
          if (completedDigest != null &&
              (transferFile.sha256 == _unknownSha256 ||
                  transferFile.sha256 == completedDigest)) {
            transferFile = transferFile.copyWith(sha256: completedDigest);
            batch = await _replaceFile(
              batch,
              index,
              transferFile,
              persist: false,
            );
          }
          batch = _markTimingValue(
            batch,
            index,
            TransferTimingStage.firstPayloadByte,
            end: true,
          );
          batch = _markTimingValue(
            batch,
            index,
            TransferTimingStage.lastPayloadByte,
            end: true,
          );
        }
        batch = _markTimingValue(
          batch,
          index,
          TransferTimingStage.durableCompletion,
          end: true,
        );
        transferFile = batch.files[index];
        final reference = transferFile.sourceReference;
        final managed =
            reference?.ownership == PhoneTransferSourceOwnership.managed;
        final transientDocument =
            reference?.kind == PhoneTransferSourceKind.androidDocumentUri &&
            reference!.persisted == false;
        transferFile = transferFile.copyWith(
          status: PhoneTransferStatus.completed,
          confirmedOffset: transferFile.size,
          clearSourceReference: transientDocument && !managed,
        );
        batch = await _replaceFile(batch, index, transferFile);
        if (managed) {
          // The stage is only given up once the row says it is not needed.
          await sourceReader.release(reference!.reference);
          transferFile = transferFile.copyWith(clearSourceReference: true);
          batch = await _replaceFile(batch, index, transferFile);
        }
        // Persisted document grants stay with the history row so Send again
        // remains available until the user removes the row. Transient grants
        // are dropped because the temporary URI permission is revoked on
        // reboot, which would leave Open, Share, and Send again exposed but
        // failing.
        _publishBatch(
          batch,
          stage: PhoneTransferProgressStage.transferring,
          currentFileIndex: index,
          currentFilename: transferFile.filename,
          bytesPerSecond: _bytesPerSecond(batch, stopwatch),
        );
        _activeTransferCancellations.remove(cancellationKey);
      }
      batch = batch.copyWith(
        status: PhoneTransferStatus.completed,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      _updateLive(batch);
      await history.upsert(batch);
      _publishSnapshot(batch);
      _publishBatch(batch, stage: PhoneTransferProgressStage.completed);
      return batch;
    } catch (error) {
      if (error is PreparationCancelled || _batchCancelled(batch.transferId)) {
        cancelOnLaptop();
        throw const PreparationCancelled();
      }
      // After a lost connection the laptop keeps the batch so that a retry can
      // resume it. Any other failure ends the attempt on both sides.
      if (!_isTransientTransferError(error)) cancelOnLaptop();
      batch = batch.copyWith(
        status: PhoneTransferStatus.failed,
        updatedAtMs: DateTime.now().millisecondsSinceEpoch,
        files: batch.files
            .map(
              (file) =>
                  file.status != PhoneTransferStatus.completed &&
                      file.status != PhoneTransferStatus.cancelled
                  ? file.copyWith(
                      status: PhoneTransferStatus.failed,
                      errorCode: _errorCode(error),
                      errorOrigin: _errorOrigin(error),
                      errorCategory: _errorCategory(error),
                      errorDetail: _errorDetail(error),
                      errorContext: _errorContext(error),
                    )
                  : file,
            )
            .toList(),
      );
      _updateLive(batch);
      await history.upsert(batch);
      _publishSnapshot(batch);
      _publishBatch(batch, stage: PhoneTransferProgressStage.failed);
      rethrow;
    } finally {
      _activeTransferCancellations.removeWhere(
        (key, _) => key.startsWith('${batch.transferId}:'),
      );
      _cleanupTrackingForBatch(batch);
      await session?.close();
    }
  }

  Future<_TransferSession> _openSession(
    PairingCode pairing,
    PhoneTransferBatch batch,
  ) async {
    final session = await _connectSession(pairing);
    try {
      _sendOffer(session, batch);
      return session;
    } catch (_) {
      await session.close();
      rethrow;
    }
  }

  Future<_TransferSession> _connectSession(PairingCode pairing) async {
    final connection = connectionFactory(pairing);
    final inbox = _TransferControlInbox(connection.transferControls);
    final session = _TransferSession(
      connection: connection,
      inbox: inbox,
      client: HttpClient(),
    );
    try {
      final connected = connection.status.firstWhere(
        (status) => status == ConnectionStatus.connected,
      );
      await connection.start();
      await connected.timeout(const Duration(seconds: 10));
      return session;
    } catch (_) {
      await session.close();
      rethrow;
    }
  }

  void _cancelBatchOnLaptop(_TransferSession session, String transferId) {
    try {
      session.connection.sendTransferControl({
        'v': 1,
        'kind': 'transfer_cancel',
        'transferId': transferId,
      });
    } on Object {
      // The socket is already gone, and the local cancel stands without it.
    }
  }

  void _sendOffer(_TransferSession session, PhoneTransferBatch batch) {
    session.connection.sendTransferControl({
      'v': 1,
      'kind': 'transfer_offer',
      'offer': _offerJson(batch),
    });
  }

  Future<_AcceptedSession> _acceptWithReconnect({
    required PairingCode pairing,
    required PhoneTransferBatch batch,
    required PhoneTransferFile transferFile,
    required _TransferSession currentSession,
    required Duration timeout,
    bool terminalOnly = false,
    bool forceReconnect = false,
    Object? cause,
  }) async {
    Object? reconnectError = cause;
    if (!forceReconnect) {
      try {
        return _AcceptedSession(
          session: currentSession,
          accepted: await currentSession.untilDisconnected(
            _waitForAcceptance(
              currentSession.inbox,
              batch,
              transferFile,
              timeout: timeout,
              terminalOnly: terminalOnly,
            ),
          ),
        );
      } catch (error) {
        _throwIfCancelled(batch.transferId);
        if (!_isTransientTransferError(error) || reconnectBackoff.isEmpty) {
          rethrow;
        }
        reconnectError = error;
      }
    }
    await currentSession.close();
    for (final delay in reconnectBackoff) {
      _throwIfCancelled(batch.transferId);
      if (delay > Duration.zero) await Future<void>.delayed(delay);
      _throwIfCancelled(batch.transferId);
      _TransferSession? replacement;
      try {
        replacement = await _openSession(pairing, batch);
        return _AcceptedSession(
          session: replacement,
          accepted: await replacement.untilDisconnected(
            _waitForAcceptance(
              replacement.inbox,
              batch,
              transferFile,
              timeout: timeout,
              terminalOnly: terminalOnly,
            ),
          ),
        );
      } catch (candidate) {
        if (_batchCancelled(batch.transferId)) {
          // This session made the offer again, so the cancel sent on the old
          // one does not cover it, and nobody else will close it.
          if (replacement != null) {
            _cancelBatchOnLaptop(replacement, batch.transferId);
            await replacement.close();
          }
          throw const PreparationCancelled();
        }
        reconnectError = candidate;
        await replacement?.close();
        if (!_isTransientTransferError(candidate)) rethrow;
      }
    }
    throw reconnectError ?? StateError('Transfer reconnect failed.');
  }

  Future<_AppliedAcceptance> _applyAcceptance({
    required PhoneTransferBatch batch,
    required int index,
    required PhoneTransferFile transferFile,
    required _AcceptedTransfer accepted,
    required Stopwatch stopwatch,
  }) async {
    final effectiveChunkBytes = TransferChunkPolicy.negotiate(
      accepted.maxChunkBytes,
      localMaximum: chunkBytes,
    );
    final updatedFile = batch.files[index].copyWith(
      status: PhoneTransferStatus.active,
      confirmedOffset: accepted.confirmedOffset,
      clearPreparationPhase: true,
    );
    final updatedBatch = await _replaceFile(
      batch,
      index,
      updatedFile,
      // One more request finishes the file, and that is written as completed.
      persist:
          transferFile.size - accepted.confirmedOffset > effectiveChunkBytes,
      publish: true,
    );
    _publishBatch(
      updatedBatch,
      stage: PhoneTransferProgressStage.transferring,
      currentFileIndex: index,
      currentFilename: updatedFile.filename,
      bytesPerSecond: _bytesPerSecond(updatedBatch, stopwatch),
    );
    return _AppliedAcceptance(
      batch: updatedBatch,
      transferFile: updatedFile,
      offset: accepted.confirmedOffset,
      effectiveChunkBytes: effectiveChunkBytes,
    );
  }

  Future<_AcceptedTransfer> _waitForAcceptance(
    _TransferControlInbox inbox,
    PhoneTransferBatch batch,
    PhoneTransferFile transferFile, {
    required Duration timeout,
    bool terminalOnly = false,
  }) async {
    final accepted = await inbox.nextWhere(
      (message) =>
          ((!terminalOnly && message['kind'] == 'transfer_accept') ||
              message['kind'] == 'transfer_file_complete' ||
              message['kind'] == 'transfer_file_failed') &&
          message['transferId'] == batch.transferId &&
          message['fileId'] == transferFile.fileId,
      timeout: timeout,
    );
    if (accepted['kind'] == 'transfer_file_failed') {
      throw _TransferRejected(
        accepted['code'] is String
            ? accepted['code']! as String
            : 'transfer_rejected',
        context: _messageErrorContext(accepted),
      );
    }
    if (accepted['kind'] == 'transfer_file_complete') {
      final digest = accepted['sha256'];
      if (digest is! String ||
          digest.length != 64 ||
          digest.contains(RegExp(r'[^a-f0-9]'))) {
        throw const FormatException(
          'Laptop returned an invalid completion digest.',
        );
      }
      if (transferFile.sha256 != _unknownSha256 &&
          digest != transferFile.sha256) {
        throw const FormatException(
          'Laptop returned an invalid completion digest.',
        );
      }
      return _AcceptedTransfer(
        confirmedOffset: transferFile.size,
        maxChunkBytes: null,
        complete: true,
        sha256: digest,
      );
    }
    final rawOffset = accepted['confirmedOffset'];
    if (rawOffset is! int || rawOffset < 0 || rawOffset > transferFile.size) {
      throw const FormatException('Laptop returned an invalid resume offset.');
    }
    return _AcceptedTransfer(
      confirmedOffset: rawOffset,
      maxChunkBytes: accepted['maxChunkBytes'],
      complete: false,
    );
  }

  Future<_ChunkResult> _putChunk({
    required PairingCode pairing,
    required EncryptedTransferChunk chunk,
    required HttpClient client,
    required int fileBytes,
    String? sha256,
  }) async {
    final path =
        '/transfer/v1/${chunk.transferId}/${chunk.fileId}?offset=${chunk.offset}';
    final auth = await createTransferHttpAuth(
      pairingSecret: pairing.secret,
      method: 'PUT',
      pathAndQuery: path,
    );
    final uri = Uri.parse('http://${pairing.host}:${pairing.port}$path');
    final request = await client.putUrl(uri);
    auth.headers.forEach(request.headers.set);
    request.headers
      ..set('x-vidyut-nonce', chunk.nonce)
      ..set('x-vidyut-plaintext-bytes', chunk.plaintextBytes.toString())
      ..contentLength = chunk.ciphertext.length;
    if (sha256 != null) {
      request.headers.set('x-vidyut-sha256', sha256);
    }
    request.add(chunk.ciphertext);
    final response = await request.close().timeout(
      TransferChunkPolicy.uploadTimeout(
        chunkBytes: chunk.ciphertext.length,
        verifiedBytes: fileBytes,
      ),
    );
    final body = await utf8.decodeStream(
      response.timeout(const Duration(seconds: 30)),
    );
    Map<String, Object?> json = {};
    if (body.isNotEmpty) {
      try {
        final decoded = jsonDecode(body);
        if (decoded is! Map) {
          throw const FormatException('Transfer response must be an object.');
        }
        json = decoded.cast<String, Object?>();
      } catch (_) {
        if (response.statusCode >= 200 && response.statusCode < 300) rethrow;
      }
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      if (json['code'] == 'offset_not_confirmed' &&
          json['confirmedOffset'] is int) {
        throw _TransferOffsetConflict(json['confirmedOffset']! as int);
      }
      if (response.statusCode == 429 || response.statusCode >= 500) {
        throw HttpException(
          (json['code'] as String?) ?? 'HTTP ${response.statusCode}',
          uri: uri,
        );
      }
      throw StateError(
        (json['code'] as String?) ?? 'HTTP ${response.statusCode}',
      );
    }
    return _ChunkResult(
      confirmedOffset: json['confirmedOffset']! as int,
      complete: json['complete'] == true,
    );
  }

  /// Applies one file's step to a running batch.
  ///
  /// Each write commits the whole history to flash, so only steps a restart
  /// depends on are persisted. [publish] shows the others on screen.
  Future<PhoneTransferBatch> _replaceFile(
    PhoneTransferBatch batch,
    int index,
    PhoneTransferFile file, {
    bool persist = true,
    bool? publish,
  }) async {
    // A finished file stays finished: the laptop has it, whatever was asked
    // while its last reply was on the way.
    if (file.status != PhoneTransferStatus.completed) {
      _throwIfCancelled(batch.transferId);
    }
    final files = [...batch.files]..[index] = file;
    final updated = batch.copyWith(
      files: files,
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
    );
    _updateLive(updated);
    if (persist) await history.upsert(updated);
    if (publish ?? persist) _publishSnapshot(updated);
    if (persist && _isTerminal(file.status)) {
      _cleanupTrackingForFile(batch.transferId, file.fileId);
    }
    return updated;
  }

  PhoneTransferBatch _markTimingValue(
    PhoneTransferBatch batch,
    int index,
    String stage, {
    bool end = false,
    int? wallEventMs,
  }) {
    final file = batch.files[index];
    final key = '${batch.transferId}:${file.fileId}';
    final anchor = _timingAnchors.putIfAbsent(key, _monotonicNow);
    final elapsed = max(0, _monotonicNow() - anchor);
    var timing = file.timing ?? _newTiming(_wallNow());
    timing = timing.mark(file.preparationAttempt, stage, elapsed, end: end);
    if (wallEventMs != null) {
      timing = stage == TransferTimingStage.offerSent
          ? timing.withWallEvents(offerWallMs: wallEventMs)
          : stage == TransferTimingStage.acceptReceived
          ? timing.withWallEvents(acceptWallMs: wallEventMs)
          : timing;
    }
    final files = [...batch.files]..[index] = file.copyWith(timing: timing);
    return batch.copyWith(files: files, updatedAtMs: _wallNow());
  }

  void _cleanupTrackingForFile(String transferId, String fileId) {
    _timingAnchors.remove('$transferId:$fileId');
    _lastPreparationPersist.removeWhere((key, _) => key.startsWith('$fileId:'));
    _lastPreparationPublish.removeWhere((key, _) => key.startsWith('$fileId:'));
  }

  void _publishSnapshot(PhoneTransferBatch batch) {
    if (!_snapshotController.isClosed) _snapshotController.add(batch);
    final terminal =
        batch.files.isNotEmpty &&
        batch.files.every((file) => _isTerminal(file.status));
    if (!terminal) {
      _terminalCallbacksSent.remove(batch.transferId);
    } else if (_terminalCallbacksSent.add(batch.transferId)) {
      final callback = onBatchTerminal;
      if (callback != null) {
        // The last file finishes just before the batch is marked finished.
        final finished = _isTerminal(batch.status)
            ? batch
            : batch.copyWith(status: _deriveBatchStatus(batch.files));
        unawaited(Future<void>.sync(() => callback(finished)));
      }
    }
  }

  void _cleanupTrackingForBatch(PhoneTransferBatch batch) {
    for (final file in batch.files) {
      if (_isTerminal(file.status)) {
        _cleanupTrackingForFile(batch.transferId, file.fileId);
      }
    }
  }

  Future<void> _discardSourceBestEffort(String reference) async {
    try {
      await sourceReader.discard(reference);
    } catch (_) {
      // A failed cleanup must not mask the preparation error.
    }
  }

  void _publish(PhoneTransferProgress value) {
    if (!_progressController.isClosed) _progressController.add(value);
  }

  void _publishBatch(
    PhoneTransferBatch batch, {
    required PhoneTransferProgressStage stage,
    int? currentFileIndex,
    String? currentFilename,
    double? bytesPerSecond,
  }) {
    _publish(
      PhoneTransferProgress(
        stage: stage,
        fileCount: batch.files.length,
        totalBytes: batch.files.fold(0, (sum, file) => sum + file.size),
        transferredBytes: batch.files.fold(
          0,
          (sum, file) => sum + file.confirmedOffset,
        ),
        currentFileIndex: currentFileIndex,
        currentFilename: currentFilename,
        bytesPerSecond: bytesPerSecond,
        transferId: batch.transferId,
        preparationPhase:
            currentFileIndex != null && currentFileIndex < batch.files.length
            ? batch.files[currentFileIndex].preparationPhase
            : null,
        preparedBytes:
            currentFileIndex != null && currentFileIndex < batch.files.length
            ? batch.files[currentFileIndex].preparedBytes
            : 0,
        preparationTotalBytes:
            currentFileIndex != null && currentFileIndex < batch.files.length
            ? batch.files[currentFileIndex].preparationTotalBytes
            : null,
        preparationStartedAt:
            currentFileIndex != null && currentFileIndex < batch.files.length
            ? batch.files[currentFileIndex].preparationStartedAt
            : null,
      ),
    );
  }

  double? _bytesPerSecond(PhoneTransferBatch batch, Stopwatch stopwatch) {
    if (stopwatch.elapsedMilliseconds == 0) return null;
    final transferred = batch.files.fold(
      0,
      (sum, file) => sum + file.confirmedOffset,
    );
    return transferred / (stopwatch.elapsedMilliseconds / 1000);
  }

  Map<String, Object?> _offerJson(PhoneTransferBatch batch) => {
    'transferId': batch.transferId,
    'batchId': batch.batchId,
    'origin': 'phone',
    'direction': 'phone_to_laptop',
    'createdAtMs': batch.createdAtMs,
    'files': batch.files
        .map(
          (file) => {
            'fileId': file.fileId,
            'filename': file.filename,
            'mime': file.mime,
            'size': file.size,
            'lastModifiedMs': file.lastModifiedMs,
            if (!file.lastModifiedKnown) 'lastModifiedKnown': false,
            'sha256': file.sha256,
            if (file.timing != null) 'senderTiming': file.timing!.toJson(),
          },
        )
        .toList(),
  };

  Future<String> _hashFile(
    File file,
    int size, {
    required _PreparationToken token,
    required Future<void> Function(int bytes) onBytes,
  }) async {
    final digest = RunningSha256(expectedBytes: size);
    final source = await file.open();
    try {
      var bytes = 0;
      while (true) {
        final chunk = await source.read(1024 * 1024);
        token.check();
        if (chunk.isEmpty) break;
        await digest.add(chunk);
        token.check();
        bytes += chunk.length;
        await onBytes(bytes);
      }
      return await digest.close();
    } finally {
      digest.dispose();
      await source.close();
    }
  }

  String _id(String prefix) {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    final hex = bytes
        .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${prefix}_$hex';
  }
}
