import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:nabd_flutter/src/api.dart';
import 'package:nabd_flutter/src/core.dart';
import 'package:nabd_flutter/src/native.dart';

/// The phone, without a phone.
class FakeNative implements NabdNative {
  String? token = 'a' * 64;
  String permission = 'granted';
  final kv = <String, String>{};
  String? secret;
  @override
  Future<void> configure(Map<String, dynamic> options) async {}
  @override
  Future<Map<String, dynamic>> deviceInfo() async => {
    'platform': 'ios',
    'token': token,
    'apns_env': 'sandbox',
    'permission': permission,
    'locale': 'ar-KW',
    'timezone': 'Asia/Kuwait',
    'app_version': '1.0.0',
    'os_version': '18.2',
    'model': 'iPhone17,1',
  };
  @override
  Future<String> requestPermission() async => permission;
  @override
  Future<String?> kvGet(String key) async => kv[key];
  @override
  Future<void> kvSet(String key, String? value) async =>
      value == null ? kv.remove(key) : kv[key] = value;
  @override
  Future<String?> secretGet() async => secret;
  @override
  Future<void> secretSet(String? value) async => secret = value;
  @override
  Future<void> clearBadge() async {}
  @override
  Future<List<Map<dynamic, dynamic>>> drainOpened() async => [];
  final la =
      <
        Map<dynamic, dynamic>
      >[]; // what iOS gave (NabdLiveActivities), taken once
  bool laOn = true;
  @override
  Future<List<Map<dynamic, dynamic>>> laTake() async {
    if (!laOn) {
      la.clear(); // like iOS: nothing is queued while stopped
      return [];
    }
    final l = List.of(la);
    la.clear();
    return l;
  }

  @override
  Future<void> laSetEnabled(bool on) async {
    laOn = on;
    if (!on) la.clear(); // like iOS: what was not sent is dropped
  }

  @override
  void setHandlers({
    required void Function() onTokenOrPermission,
    required void Function(Map<dynamic, dynamic>) onOpened,
    void Function(Map<dynamic, dynamic>)? onReceived,
  }) {}
}

class Call {
  Call(this.method, this.path, this.auth, this.body);
  final String method;
  final String path;
  final String? auth;
  final Map<String, dynamic> body;
  @override
  String toString() => '$method $path';
}

/// A tiny Nabd: remembers calls; answers like the real SDK API (service/API.md §2).
class FakeNabd {
  late HttpServer server;
  final calls = <Call>[];
  final validSecrets = <String, String>{}; // device id -> secret
  final tags = <String, Map<String, String>>{};
  final linked = <String, String?>{};
  final patches = <Map<String, dynamic>>[];
  final liveItems = <Map<String, dynamic>>[];
  int liveClears = 0;
  int?
  failStatus; // answer every call after registration with this status (then clear it yourself)
  int n = 0;
  bool down = false;
  bool logoutDown = false;
  String? refuseLoginCode;

  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/');

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((req) async {
      final text = await utf8.decoder.bind(req).join();
      final body = text.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(text) as Map<String, dynamic>;
      final auth = req.headers.value('authorization');
      calls.add(Call(req.method, req.uri.path, auth, body));
      final res = req.response..headers.contentType = ContentType.json;
      void send(int s, Object o) {
        res.statusCode = s;
        res.write(jsonEncode(o));
        res.close();
      }

      if (down) {
        return send(503, {
          'error': {'code': 'down', 'message': 'down'},
        });
      }
      final m = auth == null
          ? null
          : RegExp(r'^Device (.+)\.(.+)$').firstMatch(auth);
      final proven = m != null && validSecrets[m.group(1)] == m.group(2)
          ? m.group(1)
          : null;
      if (req.uri.path == '/v1/sdk/devices') {
        if (proven != null) {
          return send(200, {
            'device_id': proven,
            'device_secret': null,
            'linked': true,
          });
        }
        final id =
            '00000000-0000-4000-8000-${(++n).toString().padLeft(12, '0')}';
        final s = 'S' * 42 + '$n';
        validSecrets[id] = s;
        tags[id] = {};
        return send(201, {
          'device_id': id,
          'device_secret': s,
          'linked': false,
        });
      }
      if (proven == null) {
        return send(401, {
          'error': {'code': 'device_unknown', 'message': 'no'},
        });
      }
      if (failStatus != null) {
        return send(failStatus!, {
          'error': {'code': 'temporary', 'message': 'try later'},
        });
      }
      if (req.method == 'PATCH') {
        patches.add(body);
        final t = body['tags'];
        if (t is Map && t.length > 100) {
          return send(422, {
            'error': {
              'code': 'too_many_tags',
              'message': 'At most 100 tags per call.',
            },
          });
        }
        if (t is Map) {
          t.forEach(
            (k, v) => v == null
                ? tags[proven]!.remove(k)
                : tags[proven]![k as String] = '$v',
          );
        }
        return send(200, {'ok': true});
      }
      if (req.method == 'DELETE' && req.uri.path.endsWith('/live-activities')) {
        liveClears++;
        return send(200, {'ok': true, 'removed': 2});
      }
      if (req.method == 'PUT' && req.uri.path.endsWith('/live-activities')) {
        liveItems.addAll((body['items'] as List).cast<Map<String, dynamic>>());
        return send(200, {'ok': true});
      }
      if (req.uri.path.endsWith('/login')) {
        if (refuseLoginCode != null) {
          return send(403, {
            'error': {'code': refuseLoginCode, 'message': 'refused'},
          });
        }
        // like the server: a different person (also the first login) starts with no tags
        if (linked[proven] != body['external_id']) tags[proven] = {};
        linked[proven] = body['external_id'] as String?;
        return send(200, {'ok': true});
      }
      if (req.uri.path.endsWith('/logout')) {
        if (logoutDown) {
          res.statusCode = 503;
          return res.close();
        }
        linked[proven] = null;
        tags[proven] = {};
        return send(200, {'ok': true});
      }
      send(404, {
        'error': {'code': 'not_found', 'message': '?'},
      });
    });
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  late FakeNabd nabd;
  late FakeNative phone;
  var now = DateTime(2026, 12, 11, 10);
  var loginNeeded = 0;
  NabdCore make() => NabdCore(
    phone,
    NabdApi(nabd.uri, 'app-1'),
    clock: () => now,
    onLoginNeeded: () => loginNeeded++,
  );

  setUp(() async {
    nabd = FakeNabd();
    await nabd.start();
    phone = FakeNative();
    now = DateTime(2026, 12, 11, 10);
  });
  tearDown(() => nabd.stop());

  test(
    'no push token yet: nothing is sent; tags wait and go out with the first registration',
    () async {
      phone.token = null;
      final c = make();
      await c.start();
      await c.setTags({'premium': '1'});
      expect(nabd.calls, isEmpty);
      phone.token = 'b' * 64;
      await c.sync();
      expect(nabd.calls.map((x) => x.toString()), [
        'POST /v1/sdk/devices',
        'PATCH /v1/sdk/apps/app-1/devices/${c.deviceId}',
      ]);
      expect(nabd.tags[c.deviceId], {'premium': '1'});
      final reg = nabd.calls.first.body;
      expect(reg['app_id'], 'app-1');
      expect(reg['lang'], 'ar'); // from the phone's locale
      expect(reg['apns_env'], 'sandbox');
      expect(reg['sdk_version'], nabdSdkVersion);
    },
  );

  test(
    'the credential is kept (secret apart) and proves the device next time; nothing changed = no call',
    () async {
      final c = make();
      await c.start();
      expect(phone.kv['device_id'], c.deviceId);
      expect(phone.secret, isNotNull);
      expect(phone.kv.values.any((v) => v.contains(phone.secret!)), isFalse);
      nabd.calls.clear();
      final again = make();
      await again.start();
      expect(nabd.calls, isEmpty, reason: 'same fields within 24 h');
      await again.setLanguage('en');
      expect(nabd.calls.single.toString(), 'POST /v1/sdk/devices');
      expect(nabd.calls.single.auth, 'Device ${c.deviceId}.${phone.secret}');
      expect(nabd.calls.single.body['lang'], 'en');
      now = now.add(const Duration(hours: 25));
      nabd.calls.clear();
      await again.sync();
      expect(
        nabd.calls.single.toString(),
        'POST /v1/sdk/devices',
        reason: 'once a day even when nothing changed',
      );
    },
  );

  test(
    'login is sent once per day for the same user; a refused identity token is reported and dropped',
    () async {
      final c = make();
      await c.start();
      nabd.calls.clear();
      await c.login('333', 'tok');
      await c.login('333', 'tok2');
      expect(nabd.calls.map((x) => x.toString()), [
        'POST /v1/sdk/apps/app-1/devices/${c.deviceId}/login',
      ]);
      expect(nabd.calls.single.body, {
        'external_id': '333',
        'identity_token': 'tok',
      });
      nabd.refuseLoginCode = 'identity_expired';
      await expectLater(
        c.login('444', 'old'),
        throwsA(
          isA<NabdApiException>().having(
            (e) => e.code,
            'code',
            'identity_expired',
          ),
        ),
      );
      nabd.calls.clear();
      await c.sync(force: true);
      expect(
        nabd.calls.where((x) => x.path.endsWith('/login')),
        isEmpty,
        reason: 'not retried',
      );
      expect(c.externalId, '333');
    },
  );

  test(
    'a sync asked before start (token arriving during init) proves the device and keeps the login',
    () async {
      final c = make();
      await c.start();
      await c.login('333', 'tok');
      nabd.calls.clear();
      loginNeeded = 0;
      // next cold start: the native side asks for a sync before start() runs
      now = now.add(const Duration(hours: 25));
      final again = make();
      final early = again.sync(force: true);
      await again.start();
      await early;
      expect(
        nabd.calls
            .where((x) => x.path == '/v1/sdk/devices')
            .every((x) => x.auth == 'Device ${c.deviceId}.${phone.secret}'),
        isTrue,
        reason: 'registered with the saved credential',
      );
      expect(again.deviceId, c.deviceId);
      expect(nabd.linked[c.deviceId], '333', reason: 'Nabd keeps the login');
      expect(again.externalId, '333');
      expect(loginNeeded, 0);
    },
  );

  test(
    'linkedExternalId reads the saved link, also before start, and is null after a logout',
    () async {
      final c = make();
      await c.start();
      await c.login('333', 'tok');
      final again = make();
      expect(
        await again.linkedExternalId(),
        '333',
        reason: 'loaded from the phone without start()',
      );
      await again.logout();
      expect(await again.linkedExternalId(), isNull);
    },
  );

  test(
    'reachable: only when linked to that user, allowed, and the token of this run is the one Nabd accepted',
    () async {
      final c = make();
      await c.start();
      expect(await c.reachable('333'), isFalse, reason: 'not linked');
      await c.login('333', 'tok');
      expect(await c.reachable('333'), isTrue);
      expect(await c.reachable('444'), isFalse, reason: 'another user');
      phone.permission = 'denied';
      expect(await c.reachable('333'), isFalse, reason: 'notifications off');
      phone.permission = 'granted';
      phone.token = 'b' * 64; // a new token Nabd has not accepted yet
      expect(await c.reachable('333'), isFalse);
      await c.sync(force: true);
      expect(await c.reachable('333'), isTrue);
      await c.logout();
      expect(await c.reachable('333'), isFalse);
      expect(
        await c.reachable(null),
        isTrue,
        reason: 'a guest phone is reached by «everyone» messages',
      );
    },
  );

  test(
    'Nabd forgot the device (401): register again, put the tags back, ask for a fresh login',
    () async {
      final c = make();
      await c.start();
      await c.setTags({'premium': '1', 'city': 'kw'});
      await c.login('333', 'tok');
      final old = c.deviceId!;
      nabd.validSecrets.clear(); // e.g. the user was deleted on the server
      await c.setTags({'city': null});
      expect(c.deviceId, isNot(old));
      expect(nabd.tags[c.deviceId], {'premium': '1'});
      expect(
        c.externalId,
        isNull,
        reason: 'the identity token is short-lived: the app logs in again',
      );
    },
  );

  test(
    'a stale credential at registration time gets a new one: tags restored, login cleared',
    () async {
      final c = make();
      await c.start();
      await c.setTags({'premium': '1'});
      await c.login('333', 'tok');
      nabd.validSecrets.clear();
      await c.setLanguage(
        'en',
      ); // registers with a proof Nabd no longer accepts → 201 new secret
      expect(nabd.tags[c.deviceId], {'premium': '1'});
      expect(c.externalId, isNull);
    },
  );

  test('Nabd unreachable: changes wait and go out on the next sync', () async {
    final c = make();
    await c.start();
    nabd.down = true;
    expect(await c.tagsSynced(), isTrue);
    await c.setTags({'premium': '1'}); // no throw: it is kept
    expect(
      await c.tagsSynced(),
      isFalse,
      reason: 'Nabd has not accepted the tag yet',
    );
    await c.setPushEnabled(false);
    expect(phone.kv['pending'], isNotNull);
    nabd.down = false;
    nabd.calls.clear();
    final later = make(); // even after the app restarts
    await later.start();
    final patch = nabd.calls.singleWhere((x) => x.method == 'PATCH');
    expect(patch.body, {
      'tags': {'premium': '1'},
      'push_enabled': false,
    });
    expect(phone.kv['pending'], isNull);
    expect(await later.tagsSynced(), isTrue);
  });

  test(
    'Live Activity tokens from iOS go to Nabd; newest per activity wins; kept while Nabd is down',
    () async {
      final c = make();
      await c.start();
      nabd.down = true;
      phone.la.addAll([
        {
          'kind': 'start',
          'activity_type': 'DefaultLiveActivityAttributes',
          'token': 'ab' * 32,
        },
        {
          'kind': 'activity',
          'activity_id': 'order-1',
          'activity_type': 'DefaultLiveActivityAttributes',
          'token': 'cd' * 32,
        },
      ]);
      await c.sync(force: true);
      expect(nabd.liveItems, isEmpty);
      expect(
        phone.kv['la_pending'],
        isNotNull,
        reason: 'kept for the next sync, also after a restart',
      );
      // the activity ended while offline: the newer item replaces the token
      phone.la.add({
        'kind': 'activity',
        'activity_id': 'order-1',
        'activity_type': 'DefaultLiveActivityAttributes',
        'token': null,
      });
      nabd.down = false;
      final later = make();
      await later.start();
      await later.sync(force: true);
      expect(nabd.liveItems, hasLength(2));
      expect(
        nabd.liveItems.firstWhere((i) => i['kind'] == 'activity')['token'],
        isNull,
      );
      expect(
        nabd.liveItems.firstWhere((i) => i['kind'] == 'start')['token'],
        'ab' * 32,
      );
      expect(phone.kv['la_pending'], isNull);
    },
  );

  test(
    'stopLiveActivities: iOS stops reporting, nothing queued is sent, Nabd forgets the tokens (kept until it confirms)',
    () async {
      final c = make();
      await c.start();
      phone.la.add({'kind': 'start', 'activity_type': 'T', 'token': 'ab' * 32});
      nabd.down = true;
      await c.sync(force: true); // taken from iOS, waiting in Dart's queue
      expect(phone.kv['la_pending'], isNotNull);
      expect(
        await c.stopLiveActivities(),
        isFalse,
        reason: 'Nabd is down: the clear waits',
      );
      expect(
        phone.kv['la_pending'],
        isNull,
        reason: 'the unsent token is dropped',
      );
      expect(phone.kv['la_clear'], '1');
      phone.la.add({
        'kind': 'activity',
        'activity_id': 'x',
        'token': 'cd' * 32,
      }); // iOS is stopped: never taken
      nabd.down = false;
      final later = make(); // after a restart too
      await later.start();
      expect(nabd.liveClears, 1);
      expect(nabd.liveItems, isEmpty);
      expect(phone.kv['la_clear'], isNull);

      await later.resumeLiveActivities();
      phone.la.add({'kind': 'start', 'activity_type': 'T', 'token': 'ef' * 32});
      await later.sync(force: true);
      expect(nabd.liveItems.single['token'], 'ef' * 32);
      expect(await later.clearLiveActivities(), isTrue);
      expect(nabd.liveClears, 2);
    },
  );

  test('logout unlinks and clears the tags here and on Nabd', () async {
    final c = make();
    await c.start();
    await c.setTags({'premium': '1'});
    await c.login('333', 'tok');
    await c.logout();
    expect(
      nabd.calls.last.path,
      '/v1/sdk/apps/app-1/devices/${c.deviceId}/logout',
    );
    expect(nabd.tags[c.deviceId], isEmpty);
    expect(c.externalId, isNull);
    expect(phone.kv['tags'], isNull);
  });

  test('jobs run one at a time in order', () async {
    final c = make();
    final f = [
      c.start(),
      c.setTags({'a': '1'}),
      c.setTags({'b': '2'}),
      c.login('1', 't'),
    ];
    await Future.wait(f);
    expect(nabd.tags[c.deviceId], {'a': '1', 'b': '2'});
    expect(nabd.calls.first.toString(), 'POST /v1/sdk/devices');
    expect(nabd.calls.where((x) => x.path.endsWith('/login')), hasLength(1));
  });

  test(
    'tags set before the first login survive it (Nabd clears tags on login; the SDK sends them again)',
    () async {
      final c = make();
      await c.start();
      await c.setTags({'city': 'kw'});
      await c.login('333', 'tok');
      expect(nabd.tags[c.deviceId], {'city': 'kw'});
    },
  );

  test(
    'another person signing in does not inherit the previous person\'s tags',
    () async {
      final c = make();
      await c.start();
      await c.login('A', 'tok');
      await c.setTags({'vip': '1'});
      now = now.add(const Duration(minutes: 1));
      await c.login('B', 'tok');
      expect(nabd.tags[c.deviceId], isEmpty);
      nabd.validSecrets
          .clear(); // a later re-key must not send A's tags for B either
      await c.sync(force: true);
      expect(nabd.tags[c.deviceId], isEmpty);
    },
  );

  test(
    'a logout that could not reach Nabd is kept and sent later (also after a restart)',
    () async {
      final c = make();
      await c.start();
      await c.login('333', 'tok');
      nabd.logoutDown = true;
      await c.logout();
      expect(phone.kv['pending_logout'], '1');
      expect(nabd.linked[c.deviceId], '333', reason: 'not reached yet');
      nabd.logoutDown = false;
      final later = make();
      await later.start();
      expect(nabd.linked[c.deviceId], isNull);
      expect(phone.kv['pending_logout'], isNull);
    },
  );

  test(
    'temporary refusals (409, 429, 5xx) keep the changes; tags go 100 per call',
    () async {
      final c = make();
      await c.start();
      nabd.failStatus = 409;
      await c.setPushEnabled(
        false,
      ); // app paused on Nabd: kept, not thrown away
      expect(phone.kv['pending'], contains('push_enabled'));
      nabd.failStatus = null;
      final many = {for (var i = 0; i < 150; i++) 'k$i': 'v'};
      await c.setTags(many);
      expect(nabd.tags[c.deviceId]!.length, 150);
      expect(
        nabd.patches.every((p) => (p['tags'] as Map? ?? {}).length <= 100),
        isTrue,
      );
      expect(nabd.patches.any((p) => p['push_enabled'] == false), isTrue);
      expect(phone.kv['pending'], isNull);
    },
  );

  test('a tag Nabd would refuse is refused at once and never queued', () async {
    final c = make();
    await c.start();
    expect(() => c.setTags({'bad key!': '1'}), throwsArgumentError);
    expect(() => c.setTags({'k': 'x' * 257}), throwsArgumentError);
    await c.setTags({'ok': '1'});
    expect(nabd.tags[c.deviceId], {'ok': '1'});
  });

  test(
    'login before the phone has a push token says so instead of pretending',
    () async {
      phone.token = null;
      final c = make();
      await c.start();
      await expectLater(
        c.login('333', 'tok'),
        throwsA(
          isA<NabdApiException>().having(
            (e) => e.code,
            'code',
            'not_registered',
          ),
        ),
      );
    },
  );

  test('a re-key tells the app to log in again', () async {
    final c = make();
    await c.start();
    await c.login('333', 'tok');
    loginNeeded = 0;
    nabd.validSecrets.clear();
    await c.sync(force: true);
    expect(loginNeeded, 1);
    expect(c.externalId, isNull);
  });

  test('NabdOpened reads the payload the native side passes', () {
    final o = NabdOpened.fromMap({
      'm': 'msg-1',
      'u': 'https://x.test/a',
      'd': {'kind': 'disclosure', 'id': 8812},
      'action': 'open',
    });
    expect(o.messageId, 'msg-1');
    expect(o.url, 'https://x.test/a');
    expect(o.data, {'kind': 'disclosure', 'id': 8812});
    expect(o.actionId, 'open');
  });
}
