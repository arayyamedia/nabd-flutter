/// Nabd push notifications for Flutter (iPhone through APNs, Android through FCM as the pipe only).
///
/// ```dart
/// await Nabd.init(appId: 'YOUR-APP-ID', endpoint: 'https://push.trynabd.com');
/// await Nabd.promptForPermission();               // when it makes sense in your app
/// await Nabd.login(user.id, user.nabdToken);      // after sign-in, token from YOUR server
/// Nabd.onOpened.listen((o) => openLink(o.url));   // a notification was pressed
/// ```
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'src/api.dart';
import 'src/core.dart';
import 'src/native.dart';

export 'src/api.dart' show NabdApiException;
export 'src/core.dart' show NabdOpened, nabdSdkVersion;

/// The Firebase app Nabd uses on Android, ONLY to receive pushes (no Analytics, no other Firebase).
/// From the Firebase console → Project settings → Your apps (Android). These are public client ids, not secrets.
/// Leave it out if your app already sets up Firebase itself (google-services.json).
class NabdAndroidFirebase {
  const NabdAndroidFirebase({
    required this.projectId,
    required this.appId,
    required this.apiKey,
    required this.senderId,
  });
  final String projectId;
  final String appId;
  final String apiKey;
  final String senderId;

  Map<String, String> toMap() => {
    'projectId': projectId,
    'appId': appId,
    'apiKey': apiKey,
    'senderId': senderId,
  };
}

/// Who may see the notification prompt's answer.
enum NabdPermission { granted, provisional, denied, notAsked }

NabdPermission _perm(String s) => switch (s) {
  'granted' => NabdPermission.granted,
  'provisional' => NabdPermission.provisional,
  'not_asked' => NabdPermission.notAsked,
  _ => NabdPermission.denied,
};

class Nabd {
  Nabd._();

  static NabdCore? _core;
  static NabdNative _native = MethodChannelNabdNative();
  static _Lifecycle? _lifecycle;
  static final List<NabdOpened> _early = [];
  static final StreamController<NabdOpened>
  _opened = StreamController<NabdOpened>.broadcast(
    onListen: () {
      // opens that came before anyone listened (the app was started by pressing a notification); the listener is
      // already attached here, and a broadcast controller delivers these to it right after onListen returns
      final l = List.of(_early);
      _early.clear();
      l.forEach(_opened.add);
    },
  );
  static final StreamController<void> _loginNeeded =
      StreamController<void>.broadcast();
  static final StreamController<NabdOpened> _received =
      StreamController<NabdOpened>.broadcast();

  /// For tests only: a fake native side.
  @visibleForTesting
  static set native(NabdNative n) => _native = n;

  /// iPhone Live Activities: stop reporting tokens on this phone (also after a restart), and Nabd forgets the ones it
  /// has (start + running activities). For a phone handed back to another push service. True when Nabd confirmed;
  /// otherwise it is sent with the next sync. Needs [init] first.
  static Future<bool> stopLiveActivities() => _c.stopLiveActivities();

  /// Nabd forgets this phone's Live Activity tokens; reporting goes on.
  static Future<bool> clearLiveActivities() => _c.clearLiveActivities();

  /// Reports Live Activity tokens again after [stopLiveActivities].
  static Future<void> resumeLiveActivities() => _c.resumeLiveActivities();

  /// Starts Nabd. Call once, early (before runApp is fine after `WidgetsFlutterBinding.ensureInitialized()`).
  /// Does not show the permission prompt: call [promptForPermission] when it makes sense.
  static Future<void> init({
    required String appId,
    required String endpoint,
    NabdAndroidFirebase? androidFirebase,
    bool showInForeground = true,
    bool debugLog = false,
  }) async {
    if (_core != null) return;
    final running = _starting;
    if (running != null) {
      return running; // a second call waits for the first instead of returning early
    }
    final f = _init(
      appId,
      endpoint,
      androidFirebase,
      showInForeground,
      debugLog,
    );
    _starting = f;
    try {
      await f;
    } finally {
      _starting = null;
    }
  }

  static Future<void>? _starting;

  static Future<void> _init(
    String appId,
    String endpoint,
    NabdAndroidFirebase? androidFirebase,
    bool showInForeground,
    bool debugLog,
  ) async {
    final uri = Uri.parse(endpoint.endsWith('/') ? endpoint : '$endpoint/');
    if (uri.scheme != 'https' && !(kDebugMode && uri.scheme == 'http')) {
      throw ArgumentError.value(endpoint, 'endpoint', 'must be https');
    }
    final log = debugLog ? (String m) => debugPrint('[Nabd] $m') : null;
    final core = NabdCore(
      _native,
      NabdApi(uri, appId),
      log: log,
      onLoginNeeded: () => _loginNeeded.add(null),
    );
    _native.setHandlers(
      onTokenOrPermission: () => core.sync(),
      onOpened: (m) => _emit(NabdOpened.fromMap(m)),
      onReceived: (m) => _received.add(NabdOpened.fromMap(m)),
    );
    await _native.configure({
      'appId': appId,
      'endpoint': uri.toString(),
      'showInForeground': showInForeground,
      if (androidFirebase != null) 'firebase': androidFirebase.toMap(),
    });
    for (final m in await _native.drainOpened()) {
      _emit(NabdOpened.fromMap(m));
    }
    _core =
        core; // only once the native side is set up: a failed init can be called again
    _lifecycle ??= _Lifecycle()..attach();
    unawaited(core.start().catchError((Object e) => log?.call('start: $e')));
  }

  static NabdCore get _c {
    final c = _core;
    if (c == null) throw StateError('Call Nabd.init first.');
    return c;
  }

  static void _emit(NabdOpened o) {
    if (_opened.hasListener) {
      _opened.add(o);
    } else {
      _early.add(o);
    }
  }

  /// Shows the OS prompt (iOS; Android 13+) when it can still be shown. Returns the answer.
  static Future<NabdPermission> promptForPermission() async {
    final p = await _native.requestPermission();
    unawaited(_c.sync());
    return _perm(p);
  }

  /// The current answer, without asking.
  static Future<NabdPermission> get permission async =>
      _perm('${(await _native.deviceInfo())['permission'] ?? 'denied'}');

  /// Links this phone to your user. [identityToken] comes from YOUR server (API.md «Identity verification»);
  /// call after sign-in and on each app start while signed in. Throws [NabdApiException]: `identity_*` when Nabd
  /// refuses the token, `not_registered` when the phone has no push token yet, `not_sent` when Nabd could not be
  /// reached (it is retried while the token is valid; listen to [onLoginNeeded] for when a fresh one is needed).
  static Future<void> login(String externalId, String identityToken) =>
      _c.login(externalId, identityToken);

  /// Unlinks the phone from the user (and clears its tags). Pushes to «everyone» still arrive.
  static Future<void> logout() => _c.logout();

  /// The user this phone is linked to, or null (waits until the saved state is loaded).
  static Future<String?> get linkedExternalId => _c.linkedExternalId();

  /// Tags for segments and filters (a null value removes the key). Kept and re-sent until Nabd has them.
  static Future<void> setTags(Map<String, String?> tags) => _c.setTags(tags);

  /// The language of the pushes this phone gets: 'ar' or 'en' (default: the phone's language).
  static Future<void> setLanguage(String lang) => _c.setLanguage(lang);

  /// The person's own switch inside your app's settings.
  static Future<void> setPushEnabled(bool on) => _c.setPushEnabled(on);

  /// Nabd needs a fresh [login] (the device was re-registered, or a queued login expired): get a new identity
  /// token from your server and call [login] again.
  static Stream<void> get onLoginNeeded => _loginNeeded.stream;

  /// A notification (or one of its buttons) was pressed. An open that started the app arrives on the first listen.
  /// `url` and `data` come from the message: treat them like any outside link (check them before you navigate).
  static Stream<NabdOpened> get onOpened => _opened.stream;

  /// A Nabd push that arrived while the app is on screen (shown or not); [NabdOpened.actionId] is always null.
  static Stream<NabdOpened> get onReceived => _received.stream;

  /// True when every tag change so far was accepted by Nabd (see [NabdCore.tagsSynced]).
  static Future<bool> get tagsSynced => _c.tagsSynced();

  /// True when Nabd can reach this phone now, linked to [externalId] (null = a guest phone). See [NabdCore.reachable].
  static Future<bool> reachable(String? externalId) => _c.reachable(externalId);

  /// Clears the app icon badge (iOS) and Nabd's own count.
  static Future<void> clearBadge() => _native.clearBadge();

  /// This phone's Nabd device id (null until registered): useful for support and «Add as test device».
  static String? get deviceId => _core?.deviceId;

  @visibleForTesting
  static void resetForTest() {
    _core = null;
    _early.clear();
  }
}

/// Re-checks the registration when the app comes back (the person may have changed the permission in Settings).
class _Lifecycle with WidgetsBindingObserver {
  void attach() => WidgetsBinding.instance.addObserver(this);
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) Nabd._core?.sync();
  }
}
