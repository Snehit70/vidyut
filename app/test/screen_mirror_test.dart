import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:screen_mirror/screen_mirror.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('tells the native side the chosen frame rate', () async {
    const channel = MethodChannel('test/screen_mirror');
    final calls = <MethodCall>[];
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await ScreenMirror(
      methods: channel,
    ).start(url: 'ws://laptop', key: 'key', frameRate: 60);

    expect(calls.single.method, 'start');
    expect(calls.single.arguments, {
      'url': 'ws://laptop',
      'key': 'key',
      'frameRate': 60,
    });
  });
}
