import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import 'received_text_repository.dart';

/// The newest image payload received from the laptop, persisted as a file in
/// app-private storage so the UI isolate can hand it to the platform
/// clipboard channel.
class ReceivedImage {
  const ReceivedImage({required this.path, required this.mime});

  final String path;
  final String mime;
}

typedef ReceiveDirectoryProvider = Future<Directory> Function();

/// Must stay under the app files dir subtree served by the manifest's
/// FileProvider (`vidyut_received/`), or the clipboard content URI
/// cannot be built.
Future<Directory> _defaultReceiveDirectory() async {
  final support = await getApplicationSupportDirectory();
  return Directory('${support.path}/vidyut_received');
}

/// Latest-write-wins store for the newest image payload: bytes go to a file,
/// path and mime to secure storage. The foreground service isolate writes;
/// the UI isolate reads on notification tap.
class ReceivedImageRepository {
  ReceivedImageRepository(
    this._storage, {
    ReceiveDirectoryProvider? directoryProvider,
  }) : _directoryProvider = directoryProvider ?? _defaultReceiveDirectory;

  static const _latestImagePathKey = 'vidyut.receive.latestImagePath';
  static const _latestImageMimeKey = 'vidyut.receive.latestImageMime';

  final ReceivedPayloadStorage _storage;
  final ReceiveDirectoryProvider _directoryProvider;

  Future<ReceivedImage> saveLatest(List<int> bytes, String mime) async {
    return save(bytes, mime, id: null);
  }

  Future<ReceivedImage> save(
    List<int> bytes,
    String mime, {
    required String? id,
  }) async {
    final image = await stage(bytes, mime, id: id);
    await commit(image);
    return image;
  }

  /// Writes the file and nothing else, which is all a clipboard write needs.
  /// [commit] makes it durable and records it.
  Future<ReceivedImage> stage(
    List<int> bytes,
    String mime, {
    required String? id,
  }) async {
    final directory = await _directoryProvider();
    await directory.create(recursive: true);
    final file = File(
      '${directory.path}/${id == null ? 'latest' : _storageId(id)}.${_extensionFor(mime)}',
    );
    await file.writeAsBytes(bytes);
    return ReceivedImage(path: file.path, mime: mime);
  }

  /// Syncs a staged [image] to disk, prunes old files and, unless a newer copy
  /// has replaced it ([latest] false), makes it the latest image.
  Future<void> commit(ReceivedImage image, {bool latest = true}) async {
    final file = File(image.path);
    // fsync covers the whole file, whichever descriptor wrote it.
    final handle = await file.open(mode: FileMode.append);
    try {
      await handle.flush();
    } finally {
      await handle.close();
    }
    await _prune(file.parent, keep: {file.path});
    if (!latest) return;
    await _storage.write(_latestImagePathKey, image.path);
    await _storage.write(_latestImageMimeKey, image.mime);
  }

  Future<ReceivedImage?> loadById(String id) async {
    final directory = await _directoryProvider();
    if (!await directory.exists()) return null;
    final file = directory
        .listSync()
        .whereType<File>()
        .where(
          (entry) =>
              entry.path.split('/').last.startsWith('${_storageId(id)}.'),
        )
        .firstOrNull;
    if (file == null) return null;
    return ReceivedImage(path: file.path, mime: _mimeFor(file.path));
  }

  Future<ReceivedImage?> loadLatest() async {
    final path = await _storage.read(_latestImagePathKey);
    final mime = await _storage.read(_latestImageMimeKey);
    if (path == null || mime == null) return null;
    if (!await File(path).exists()) return null;
    return ReceivedImage(path: path, mime: mime);
  }

  String _extensionFor(String mime) {
    return switch (mime) {
      'image/png' => 'png',
      'image/jpeg' => 'jpg',
      'image/gif' => 'gif',
      'image/webp' => 'webp',
      'image/bmp' => 'bmp',
      _ => 'img',
    };
  }

  String _mimeFor(String path) => switch (path.split('.').last) {
    'png' => 'image/png',
    'jpg' => 'image/jpeg',
    'webp' => 'image/webp',
    _ => 'image/*',
  };

  Future<void> _prune(Directory directory, {required Set<String> keep}) async {
    final files = directory.listSync().whereType<File>().toList()
      ..sort((a, b) => b.statSync().modified.compareTo(a.statSync().modified));
    final retained = <String>{...keep};
    final payloadFiles = files.where(
      (file) => !file.path.split('/').last.startsWith('latest.'),
    );
    retained.addAll(payloadFiles.take(30).map((file) => file.path));
    for (final file in files) {
      if (retained.contains(file.path)) continue;
      try {
        await file.delete();
      } on PathNotFoundException {
        // Another image received at the same time pruned it first.
      }
    }
  }

  String _storageId(String id) => base64Url.encode(utf8.encode(id));
}
