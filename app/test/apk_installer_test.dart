import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:vidyut/src/update/apk_installer.dart';
import 'package:vidyut/src/update/github_update_checker.dart';

void main() {
  late Directory temp;

  setUp(() => temp = Directory.systemTemp.createTempSync('vidyut_apk'));
  tearDown(() => temp.deleteSync(recursive: true));

  UpdateAvailable release(String base) => UpdateAvailable(
    version: const SemVer(9, 0, 0),
    tagName: 'v9.0.0',
    releaseNotes: '',
    downloadUrl: '$base/app.apk',
    assetName: 'app.apk',
    sha256Url: '$base/app.apk.sha256',
  );

  test('reports a failure when the update folder cannot be made', () async {
    // A file where the temporary directory should be.
    final blocked = File('${temp.path}/file')..writeAsStringSync('');

    final result = await ApkInstaller(
      temporaryDirectory: () async => Directory(blocked.path),
    ).download(release('http://127.0.0.1:1'), onProgress: (_) {});

    expect(result, isA<ApkDownloadFailed>());
  });

  test('closes and removes the file of a download cut short', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((request) async {
      if (request.uri.path.endsWith('.sha256')) {
        request.response.write('a' * 64);
        await request.response.close();
        return;
      }
      request.response.contentLength = 1024 * 1024;
      final socket = await request.response.detachSocket();
      socket.add(List.filled(64 * 1024, 1));
      await socket.flush();
      socket.destroy();
    });

    final result = await ApkInstaller(
      temporaryDirectory: () async => temp,
    ).download(release('http://127.0.0.1:${server.port}'), onProgress: (_) {});

    expect(result, isA<ApkDownloadFailed>());
    expect(Directory('${temp.path}/vidyut_updates').listSync(), isEmpty);
    final open = Directory('/proc/self/fd')
        .listSync(followLinks: false)
        .whereType<Link>()
        .map((link) {
          try {
            return link.targetSync();
          } on FileSystemException {
            return '';
          }
        });
    expect(open.where((path) => path.contains(temp.path)), isEmpty);
  }, testOn: 'linux');
}
