import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as hashes;
import 'package:vidyut_files/vidyut_files.dart';

/// Below this, starting an isolate costs more than hashing in place.
const _inlineHashBytes = 256 * 1024;

/// The running SHA-256 of a file that is being read in order.
///
/// Dart hashes tens of megabytes a second on a phone, which would freeze the
/// Files screen and hold up the network if it ran between chunks. Anything
/// that is not small is hashed on an isolate of its own.
abstract interface class RunningSha256 {
  factory RunningSha256({required int expectedBytes}) =>
      expectedBytes <= _inlineHashBytes ? _InlineSha256() : _IsolateSha256();

  /// Completes once [bytes] are hashed, so a caller that waits holds at most
  /// one chunk.
  Future<void> add(List<int> bytes);

  /// The digest of everything added. Nothing can be added afterwards.
  Future<String> close();

  /// Frees the isolate. Safe to call at any point, and more than once.
  void dispose();
}

class _InlineSha256 implements RunningSha256 {
  _InlineSha256() {
    _digest = hashes.sha256.startChunkedConversion(_sink);
  }

  final _sink = AccumulatorSink<hashes.Digest>();
  late final Sink<List<int>> _digest;

  @override
  Future<void> add(List<int> bytes) async => _digest.add(bytes);

  @override
  Future<String> close() async {
    _digest.close();
    return _sink.events.single.toString();
  }

  @override
  void dispose() {}
}

class _IsolateSha256 implements RunningSha256 {
  _IsolateSha256() {
    _replies.listen(_receive);
    Isolate.spawn(
      _hashInIsolate,
      _replies.sendPort,
      onError: _replies.sendPort,
      onExit: _replies.sendPort,
      debugName: 'transfer hash',
    ).then<void>((isolate) {
      _isolate = isolate;
      if (_disposed) isolate.kill(priority: Isolate.immediate);
    }, onError: _fail);
  }

  final _replies = ReceivePort();
  final _commands = Completer<SendPort>();
  final _waiting = Queue<Completer<String>>();
  Isolate? _isolate;
  bool _disposed = false;

  void _receive(Object? message) {
    if (message is SendPort) {
      _commands.complete(message);
    } else if (message is String) {
      _waiting.removeFirst().complete(message);
    } else {
      // An uncaught error (a list) or an exit (null).
      _fail(StateError('Hashing stopped: $message'));
    }
  }

  void _fail(Object error) {
    if (!_commands.isCompleted) {
      _commands.completeError(error);
      _commands.future.ignore();
    }
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().completeError(error);
    }
    dispose();
  }

  Future<String> _request(Object? command) async {
    final commands = await _commands.future;
    if (_disposed) throw StateError('Hashing stopped.');
    final reply = Completer<String>();
    _waiting.add(reply);
    commands.send(command);
    return reply.future;
  }

  @override
  Future<void> add(List<int> bytes) => _request(
    TransferableTypedData.fromList([
      bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
    ]),
  );

  @override
  Future<String> close() => _request(null);

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _replies.close();
    _isolate?.kill(priority: Isolate.immediate);
    _fail(StateError('Hashing stopped.'));
  }
}

void _hashInIsolate(SendPort replies) {
  final commands = ReceivePort();
  final sink = AccumulatorSink<hashes.Digest>();
  final digest = hashes.sha256.startChunkedConversion(sink);
  commands.listen((command) {
    if (command is TransferableTypedData) {
      digest.add(command.materialize().asUint8List());
      replies.send('');
      return;
    }
    digest.close();
    replies.send(sink.events.single.toString());
  });
  replies.send(commands.sendPort);
}

/// The SHA-256 of what is on disk at [path].
///
/// Android's own digest is many times faster than Dart's. Dart is the
/// fallback: a wrong guess about the platform costs time, not the file.
Future<String> hashFileSha256(String path) async {
  if (Platform.isAndroid) {
    try {
      return await const VidyutFiles().hashSource(Uri.file(path).toString());
    } on Object {
      // Fall through to the Dart digest below.
    }
  }
  return Isolate.run(() {
    final sink = AccumulatorSink<hashes.Digest>();
    final digest = hashes.sha256.startChunkedConversion(sink);
    final file = File(path).openSync();
    try {
      final buffer = Uint8List(_inlineHashBytes);
      while (true) {
        final count = file.readIntoSync(buffer);
        if (count == 0) break;
        digest.add(Uint8List.sublistView(buffer, 0, count));
      }
    } finally {
      file.closeSync();
    }
    digest.close();
    return sink.events.single.toString();
  }, debugName: 'transfer hash');
}
