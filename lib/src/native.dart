// What the SDK needs from iOS / Android. One MethodChannel ("nabd"); an interface so the core can be tested.
import 'package:flutter/services.dart';

abstract class NabdNative {
  /// Saves the app id + endpoint where the notification extension (iOS) and the FCM service (Android) can read
  /// them, sets up categories / the default channel, and asks the OS for the push token.
  Future<void> configure(Map<String, dynamic> options);

  /// platform, token (null until the OS gives one), apns_env, permission, locale, timezone, app_version,
  /// os_version, model.
  Future<Map<String, dynamic>> deviceInfo();

  /// Shows the OS permission prompt when it can still be shown; returns the permission afterwards.
  Future<String> requestPermission();

  Future<String?> kvGet(String key);

  /// null removes the key
  Future<void> kvSet(String key, String? value);

  /// The device secret lives in the Keychain (iOS) / app-private storage (Android), apart from the rest.
  Future<String?> secretGet();
  Future<void> secretSet(String? value);

  Future<void> clearBadge();

  /// Opens that happened before Dart was listening (cold start); each is returned once.
  Future<List<Map<dynamic, dynamic>>> drainOpened();

  /// Live Activity tokens iOS gave since the last call (NabdLiveActivities); each is returned once.
  Future<List<Map<dynamic, dynamic>>> laTake();

  /// Stops (false) or resumes (true) Live Activity token reporting on iOS; kept across launches.
  Future<void> laSetEnabled(bool on);

  /// Native → Dart: a new push token, a permission change, or a notification was pressed.
  void setHandlers({
    required void Function() onTokenOrPermission,
    required void Function(Map<dynamic, dynamic>) onOpened,
    void Function(Map<dynamic, dynamic>)? onReceived,
  });
}

class MethodChannelNabdNative implements NabdNative {
  MethodChannelNabdNative([MethodChannel? channel])
    : _c = channel ?? const MethodChannel('nabd');
  final MethodChannel _c;

  @override
  Future<void> configure(Map<String, dynamic> options) =>
      _c.invokeMethod('configure', options);

  @override
  Future<Map<String, dynamic>> deviceInfo() async {
    final m = await _c.invokeMapMethod<String, dynamic>('deviceInfo');
    return m ?? const {};
  }

  @override
  Future<String> requestPermission() async =>
      (await _c.invokeMethod<String>('requestPermission')) ?? 'denied';

  @override
  Future<String?> kvGet(String key) =>
      _c.invokeMethod<String>('kvGet', {'key': key});

  @override
  Future<void> kvSet(String key, String? value) =>
      _c.invokeMethod('kvSet', {'key': key, 'value': value});

  @override
  Future<String?> secretGet() => _c.invokeMethod<String>('secretGet');

  @override
  Future<void> secretSet(String? value) =>
      _c.invokeMethod('secretSet', {'value': value});

  @override
  Future<void> clearBadge() => _c.invokeMethod('clearBadge');

  @override
  Future<List<Map<dynamic, dynamic>>> drainOpened() async {
    final l = await _c.invokeListMethod<dynamic>('drainOpened');
    return (l ?? const []).whereType<Map<dynamic, dynamic>>().toList();
  }

  @override
  Future<List<Map<dynamic, dynamic>>> laTake() async {
    final l = await _c.invokeListMethod<dynamic>('laTake');
    return (l ?? const []).whereType<Map<dynamic, dynamic>>().toList();
  }

  @override
  Future<void> laSetEnabled(bool on) =>
      _c.invokeMethod('laSetEnabled', {'on': on});

  @override
  void setHandlers({
    required void Function() onTokenOrPermission,
    required void Function(Map<dynamic, dynamic>) onOpened,
    void Function(Map<dynamic, dynamic>)? onReceived,
  }) {
    _c.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'token':
        case 'permission':
          onTokenOrPermission();
        case 'opened':
          final a = call.arguments;
          if (a is Map) onOpened(a);
        case 'received':
          final a = call.arguments;
          if (a is Map) onReceived?.call(a);
      }
      return null;
    });
  }
}
