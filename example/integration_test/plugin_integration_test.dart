// Runs on a simulator / emulator against a local Nabd API:
//   flutter test integration_test --dart-define=NABD_APP_ID=<app id> --dart-define=NABD_ENDPOINT=https://push.trynabd.com
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:nabd_flutter/nabd_flutter.dart';
import 'package:nabd_flutter/src/native.dart';

const _appId = String.fromEnvironment('NABD_APP_ID');
const _endpoint = String.fromEnvironment(
  'NABD_ENDPOINT',
  defaultValue: 'https://push.trynabd.com',
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final native = MethodChannelNabdNative();

  testWidgets('native storage keeps values, the secret apart', (t) async {
    await native.kvSet('it.check', 'v1');
    expect(await native.kvGet('it.check'), 'v1');
    await native.kvSet('it.check', null);
    expect(await native.kvGet('it.check'), isNull);
    final before = await native.secretGet();
    await native.secretSet('s-it');
    expect(await native.secretGet(), 's-it');
    await native.secretSet(before);
  });

  testWidgets('device info has what Nabd needs', (t) async {
    final i = await native.deviceInfo();
    expect(i['platform'], anyOf('ios', 'android'));
    expect(
      i['permission'],
      anyOf('granted', 'denied', 'provisional', 'not_asked'),
    );
    expect('${i['locale']}', isNotEmpty);
    expect('${i['timezone']}', isNotEmpty);
    expect('${i['model']}', isNotEmpty);
    if (i['platform'] == 'ios') {
      expect(i['apns_env'], anyOf('sandbox', 'production'));
    }
  });

  testWidgets('init registers with the local Nabd once the OS gives a token', (
    t,
  ) async {
    if (_appId.isEmpty) return markTestSkipped('no NABD_APP_ID');
    await Nabd.init(appId: _appId, endpoint: _endpoint, debugLog: true);
    String? token;
    for (var i = 0; i < 40 && Nabd.deviceId == null; i++) {
      await t.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 250)),
      );
      token ??= (await native.deviceInfo())['token'] as String?;
    }
    if (token == null) {
      return markTestSkipped('this simulator gave no push token');
    }
    expect(Nabd.deviceId, isNotNull);
    await Nabd.setTags({'it': '1'});
  });
}
