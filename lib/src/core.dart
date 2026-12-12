// The SDK's brain, platform-free so it can be tested: keeps the device registered, logged in and tagged,
// queues what cannot be sent yet, and recovers when Nabd no longer accepts the stored credential.
import 'dart:async';
import 'dart:convert';

import 'api.dart';
import 'native.dart';

/// Bumped when the phone side learns a new payload field. Nabd sends older SDKs a plain notification
/// (App settings → «Android: SDK draws from version»).
const int nabdSdkVersion = 1;

/// A notification the person pressed (or one of its buttons).
class NabdOpened {
  NabdOpened({required this.messageId, this.url, this.data, this.actionId});

  factory NabdOpened.fromMap(Map<dynamic, dynamic> m) {
    final d = m['d'];
    return NabdOpened(
      messageId: '${m['m'] ?? ''}',
      url: m['u'] is String ? m['u'] as String : null,
      data: d is Map ? d.map((k, v) => MapEntry('$k', v)) : null,
      actionId: m['action'] is String ? m['action'] as String : null,
    );
  }

  /// The Nabd message id (matches the dashboard and the server API).
  final String messageId;

  /// The link to open: the button's own link when a button was pressed, else the message link.
  final String? url;

  /// «Data for the app» from the message.
  final Map<String, dynamic>? data;

  /// The id of the pressed button, or null when the notification itself was pressed.
  final String? actionId;

  @override
  String toString() =>
      'NabdOpened($messageId, url: $url, action: $actionId, data: $data)';
}

typedef NabdLog = void Function(String message);

/// The rules Nabd applies to tags (https://trynabd.com/docs/api-reference): checked here so a bad tag is refused at once, never queued.
final _tagKey = RegExp(r'^[A-Za-z0-9_.:-]{1,64}$');
const _maxTagsPerCall = 100;
const _maxTagsPerDevice = 200;

class NabdCore {
  NabdCore(
    this.native,
    this.api, {
    DateTime Function()? clock,
    NabdLog? log,
    void Function()? onLoginNeeded,
  }) : _now = clock ?? DateTime.now,
       _log = log ?? ((_) {}),
       _loginNeeded = onLoginNeeded ?? (() {});

  final NabdNative native;
  final NabdApi api;
  final DateTime Function() _now;
  final NabdLog _log;
  final void Function() _loginNeeded;

  static const _resyncEvery = Duration(hours: 24);
  static const _reloginEvery = Duration(hours: 24);

  DeviceCredential? _cred;
  String? _lang;
  String? _linkedExt;
  DateTime? _linkedAt;
  Map<String, String> _tags =
      {}; // what the app set for the current person; restored if Nabd re-keys the device
  Map<String, dynamic> _pending =
      {}; // PATCH fields not yet accepted (tags merged, push_enabled)
  bool _pendingLogout =
      false; // kept until Nabd confirms: the last person's pushes must stop on a shared phone
  ({String ext, String token})?
  _pendingLogin; // in memory only: identity tokens are short-lived
  Map<String, dynamic> _la =
      {}; // Live Activity tokens not yet accepted, newest per start type / activity id
  bool _laClear =
      false; // Nabd must forget this phone's Live Activity tokens (kept until it confirms)
  Future<void> _tail = Future.value();

  String? get deviceId => _cred?.id;
  String? get externalId => _linkedExt;

  /// Runs jobs one at a time, in order; a failed job never blocks the next.
  /// Every job first loads what this phone saved (once). The native side can ask for a sync while Nabd.init is
  /// still running (the APNs token arrives during configure), before start(): without the saved credential that
  /// sync registered as a stranger, Nabd issued a new secret and dropped the login, while the saved «linked» made
  /// the app's next login a no-op (sim walk 12-11: every cold start lost the user).
  Future<T> _serial<T>(Future<T> Function() f) {
    final r = _tail.then((_) async {
      await _ensureLoaded();
      return f();
    });
    _tail = r.then((_) {}, onError: (_) {});
    return r;
  }

  Future<void>? _loading;
  Future<void> _ensureLoaded() {
    final l = _loading ??= _load();
    return l.catchError((Object e) {
      _loading = null; // a failed read is tried again by the next job
      throw e;
    });
  }

  Future<void> start() => _serial(() => _sync(false));

  Future<void> _load() async {
    final id = await native.kvGet('device_id');
    final secret = await native.secretGet();
    _cred = id != null && secret != null ? DeviceCredential(id, secret) : null;
    _lang = await native.kvGet('lang');
    _linkedExt = await native.kvGet('linked_ext');
    _linkedAt = DateTime.tryParse(await native.kvGet('linked_at') ?? '');
    _tags = _decodeStrMap(await native.kvGet('tags'));
    _pending = _decodeMap(await native.kvGet('pending'));
    _pendingLogout = await native.kvGet('pending_logout') == '1';
    _la = _decodeMap(await native.kvGet('la_pending'));
    _laClear = await native.kvGet('la_clear') == '1';
  }

  /// Registers or refreshes the device when anything changed (token, permission, language, version…) or once a day.
  Future<void> sync({bool force = false}) => _serial(() => _sync(force));

  Future<void> setLanguage(String lang) => _serial(() async {
    if (lang != 'ar' && lang != 'en') {
      throw ArgumentError.value(lang, 'lang', 'must be "ar" or "en"');
    }
    _lang = lang;
    await native.kvSet('lang', lang);
    await _sync(false);
  });

  /// Links the device to [externalId]. Throws [NabdApiException]: `not_registered` (no push token yet, call again
  /// later with a fresh token), `identity_*` (403, the token was refused), or a network error.
  Future<void> login(
    String externalId,
    String identityToken,
  ) => _serial(() async {
    if (externalId.isEmpty) {
      throw ArgumentError.value(externalId, 'externalId', 'must not be empty');
    }
    final fresh =
        _linkedAt != null && _now().difference(_linkedAt!) < _reloginEvery;
    if (_linkedExt == externalId && fresh && _cred != null && !_pendingLogout) {
      return;
    }
    if (_cred == null) await _register(false);
    if (_cred == null) {
      throw NabdApiException(
        0,
        'not_registered',
        'This phone has no push token yet; call login again later.',
      );
    }
    _pendingLogin = (ext: externalId, token: identityToken);
    await _flush(foreground: true);
    if (_pendingLogin != null) {
      // not refused, but not sent either (network): kept for the next sync while the token is still valid
      throw NabdApiException(
        0,
        'not_sent',
        'Nabd could not be reached; the login will be retried.',
      );
    }
  });

  /// True when Nabd can reach this phone right now: notifications allowed, the push token of this run is the one Nabd
  /// accepted, and the phone is linked to [externalId] (null = to nobody: a guest phone, reached by «everyone»
  /// messages). An app that runs another push SDK next to Nabd can use it to decide per phone which one delivers.
  Future<bool> reachable(String? externalId) => _serial(() async {
    if (_cred == null || _linkedExt != externalId) return false;
    if (externalId != null && _pendingLogout) return false;
    final info = await native.deviceInfo();
    final token = info['token'];
    if (token is! String || token.isEmpty || info['permission'] != 'granted') {
      return false;
    }
    return await native.kvGet('sync_token') == token;
  });

  /// The user this phone is linked to (after the saved state is loaded), or null. For an app's own checks, e.g. a phone
  /// with nobody signed in must be linked to nobody.
  Future<String?> linkedExternalId() =>
      _serial(() async => _pendingLogout ? null : _linkedExt);

  Future<void> logout() => _serial(() async {
    _pendingLogin = null;
    if (_linkedExt != null || _cred != null) {
      _pendingLogout = true;
      await native.kvSet('pending_logout', '1');
    }
    await _setLinked(null);
    await _clearTags(); // Nabd drops the tags with the login
    await _flush(foreground: false);
  });

  /// Sets tags on this device (a null value removes the key). Kept and re-sent until Nabd accepts them.
  /// Throws [ArgumentError] for a key or value Nabd would refuse.
  Future<void> setTags(Map<String, String?> tags) => _serial(() async {
    tags.forEach((k, v) {
      if (!_tagKey.hasMatch(k)) {
        throw ArgumentError.value(
          k,
          'tags',
          'keys are 1 to 64 letters, digits, _ . : or -',
        );
      }
      if (v != null && v.length > 256) {
        throw ArgumentError.value(
          k,
          'tags',
          'values are 256 characters at most',
        );
      }
    });
    final next = Map.of(_tags);
    tags.forEach((k, v) => v == null ? next.remove(k) : next[k] = v);
    if (next.length > _maxTagsPerDevice) {
      throw ArgumentError.value(
        next.length,
        'tags',
        'a device holds $_maxTagsPerDevice tags at most',
      );
    }
    _tags = next;
    final t = Map<String, dynamic>.from(_pending['tags'] as Map? ?? const {})
      ..addAll(tags);
    _pending['tags'] = t;
    await native.kvSet('tags', jsonEncode(_tags));
    await _savePending();
    await _flush(foreground: true);
  });

  /// True when every tag change so far was accepted by Nabd (nothing waiting to be re-sent) and the device is registered.
  /// An app that must not act before Nabd knows a tag (e.g. leaving another push service) checks this after [setTags].
  Future<bool> tagsSynced() =>
      _serial(() async => _cred != null && !_pending.containsKey('tags'));

  /// The person's own switch in the app's settings (separate from the phone's permission).
  Future<void> setPushEnabled(bool on) => _serial(() async {
    _pending['push_enabled'] = on;
    await _savePending();
    await _flush(foreground: true);
  });

  // ---------------------------------------------------------------------------------------------------------

  Future<void> _sync(bool force) async {
    await _register(force);
    await _flush(foreground: false);
  }

  /// POST /v1/sdk/devices when needed. Returns true when the device holds a credential Nabd accepted.
  Future<bool> _register(bool force) async {
    final info = await native.deviceInfo();
    final token = info['token'];
    if (token is! String || token.isEmpty) {
      _log('no push token yet; registering when it arrives');
      return false;
    }
    final platform = '${info['platform']}';
    final locale = '${info['locale'] ?? ''}'.toLowerCase();
    final fields = <String, dynamic>{
      'platform': platform,
      'token': token,
      if (platform == 'ios') 'apns_env': info['apns_env'] ?? 'production',
      'permission': info['permission'] ?? 'not_asked',
      'lang': _lang ?? (locale.startsWith('ar') ? 'ar' : 'en'),
      if (info['timezone'] != null) 'timezone': info['timezone'],
      if (info['app_version'] != null) 'app_version': info['app_version'],
      if (info['os_version'] != null) 'os_version': info['os_version'],
      if (info['model'] != null) 'model': info['model'],
      'sdk_version': nabdSdkVersion,
    };
    final sig = jsonEncode(fields);
    final lastAt = int.tryParse(await native.kvGet('sync_at') ?? '');
    final recent =
        lastAt != null &&
        _now().millisecondsSinceEpoch - lastAt < _resyncEvery.inMilliseconds;
    if (!force &&
        _cred != null &&
        recent &&
        sig == await native.kvGet('sync_sig')) {
      return true;
    }
    try {
      final r = await api.register(fields, _cred);
      if (r.newSecret != null) {
        await _rekeyed(DeviceCredential(r.deviceId, r.newSecret!));
      }
      await native.kvSet('sync_sig', sig);
      await native.kvSet('sync_at', '${_now().millisecondsSinceEpoch}');
      await native.kvSet('sync_token', token);
      return true;
    } catch (e) {
      _log('register: $e');
      return false;
    }
  }

  /// A new credential means Nabd dropped the login link and the tags: tags go again, the app logs in again.
  Future<void> _rekeyed(DeviceCredential c) async {
    _cred = c;
    await native.kvSet('device_id', c.id);
    await native.secretSet(c.secret);
    _pendingLogout = false; // the new identity is linked to nobody
    await native.kvSet('pending_logout', null);
    await _requeueTags();
    if (_linkedExt != null) {
      _log('device re-keyed: login again with a fresh identity token');
      await _setLinked(null);
      _loginNeeded();
    }
  }

  static bool _retryable(int status) =>
      status == 408 ||
      status == 409 ||
      status == 425 ||
      status == 429 ||
      status >= 500;

  /// Sends what is queued, in the order Nabd needs: logout, login (which clears tags on a new person), then the
  /// device fields and tags (100 per call). Network trouble and temporary errors keep it queued for the next sync;
  /// a request Nabd refuses (4xx) is dropped and, when [foreground], reported to the caller. A 401 means the stored
  /// credential is gone: register again once, then retry.
  Future<void> _flush({required bool foreground, bool retried = false}) async {
    final c = _cred;
    if (c == null) {
      if (_pendingLogout) {
        _pendingLogout =
            false; // never registered with this identity: nobody is linked
        await native.kvSet('pending_logout', null);
      }
      return; // the rest is kept until the device registers
    }
    var stage = 'logout';
    try {
      if (_pendingLogout) {
        await api.logout(c);
        _pendingLogout = false;
        await native.kvSet('pending_logout', null);
      }
      final l = _pendingLogin;
      if (l != null) {
        stage = 'login';
        final before = _linkedExt;
        await api.login(c, l.ext, l.token);
        _pendingLogin = null;
        await _setLinked(l.ext);
        if (before != l.ext) {
          // Nabd cleared the tags with the change of person. Tags set while nobody was signed in belong to this
          // phone and go again; the previous person's tags do not follow the next one.
          if (before == null) {
            await _requeueTags();
          } else {
            await _clearTags();
          }
        }
      }
      stage = 'update';
      while (_pending.isNotEmpty) {
        final batch = _nextBatch();
        await api.update(c, batch);
        _consume(batch);
        await _savePending();
      }
      stage = 'live';
      if (_laClear) {
        await api.clearLiveActivities(c);
        _laClear = false;
        await native.kvSet('la_clear', null);
      }
      await _takeLiveActivityTokens();
      while (_la.isNotEmpty) {
        final keys = _la.keys.take(20).toList();
        await api.liveActivities(c, [
          for (final k in keys) Map<String, dynamic>.from(_la[k] as Map),
        ]);
        keys.forEach(_la.remove);
        await _saveLa();
      }
    } on NabdApiException catch (e) {
      if (e.status == 401 && !retried) {
        await _forget();
        if (await _register(true)) {
          return _flush(foreground: foreground, retried: true);
        }
        return;
      }
      if (e.status >= 400 && e.status < 500 && !_retryable(e.status)) {
        switch (stage) {
          case 'logout':
            _pendingLogout = false;
            await native.kvSet('pending_logout', null);
          case 'login':
            _pendingLogin = null;
            if (!foreground) _loginNeeded();
          case 'live':
            _la = {};
            await _saveLa();
            _laClear = false;
            await native.kvSet('la_clear', null);
          default:
            _pending = {};
            await _savePending();
        }
        _log('$stage refused: $e');
        if (foreground) rethrow;
        return;
      }
      _log('$stage: $e (kept, will retry)');
    } catch (e) {
      _log('$stage: $e (kept, will retry)');
    }
  }

  /// The next PATCH: the other fields plus at most 100 tag keys.
  Map<String, dynamic> _nextBatch() {
    final b = Map<String, dynamic>.from(_pending)..remove('tags');
    final t = _pending['tags'] as Map?;
    if (t != null && t.isNotEmpty) {
      b['tags'] = Map.fromEntries(t.entries.take(_maxTagsPerCall));
    }
    return b;
  }

  void _consume(Map<String, dynamic> batch) {
    final t = Map<String, dynamic>.from(_pending['tags'] as Map? ?? const {});
    (batch['tags'] as Map? ?? const {}).keys.forEach(t.remove);
    _pending = {if (t.isNotEmpty) 'tags': t};
  }

  Future<void> _requeueTags() async {
    if (_tags.isEmpty) return;
    final t = Map<String, dynamic>.from(_pending['tags'] as Map? ?? const {});
    _tags.forEach((k, v) => t.putIfAbsent(k, () => v));
    _pending['tags'] = t;
    await _savePending();
  }

  Future<void> _clearTags() async {
    _tags = {};
    _pending.remove('tags');
    await _savePending();
    await native.kvSet('tags', null);
  }

  Future<void> _forget() async {
    _cred = null;
    await native.kvSet('device_id', null);
    await native.secretSet(null);
    await native.kvSet('sync_sig', null);
  }

  Future<void> _setLinked(String? ext) async {
    _linkedExt = ext;
    _linkedAt = ext == null ? null : _now();
    await native.kvSet('linked_ext', ext);
    await native.kvSet('linked_at', _linkedAt?.toIso8601String());
  }

  /// Stops Live Activities through Nabd on this phone: iOS stops reporting tokens (also after a restart), what was
  /// not sent is dropped, and Nabd forgets this phone's tokens. True when Nabd confirmed; otherwise it is kept and
  /// sent with the next sync.
  Future<bool> stopLiveActivities() => _serial(() async {
    try {
      await native.laSetEnabled(false);
    } catch (_) {} // an older native side
    return _clearLa();
  });

  /// Nabd forgets this phone's Live Activity tokens; reporting goes on (new tokens are sent again).
  Future<bool> clearLiveActivities() => _serial(_clearLa);

  /// Reports Live Activity tokens again after [stopLiveActivities] (the newest ones of this launch go at once).
  Future<void> resumeLiveActivities() => _serial(() async {
    _laClear = false;
    await native.kvSet('la_clear', null);
    try {
      await native.laSetEnabled(true);
    } catch (_) {}
    await _flush(foreground: false);
  });

  Future<bool> _clearLa() async {
    _la = {};
    await _saveLa();
    _laClear = true;
    await native.kvSet('la_clear', '1');
    await _flush(foreground: false);
    return !_laClear;
  }

  /// Moves the tokens iOS gave (NabdLiveActivities) into this queue: kept until Nabd accepts them.
  Future<void> _takeLiveActivityTokens() async {
    List<Map<dynamic, dynamic>> got;
    try {
      got = await native.laTake();
    } catch (_) {
      return; // an older native side without Live Activities
    }
    if (got.isEmpty) return;
    for (final m in got) {
      final item = m.map((k, v) => MapEntry('$k', v));
      final key = item['kind'] == 'start'
          ? 's:${item['activity_type']}'
          : 'a:${item['activity_id']}';
      _la[key] = item;
    }
    await _saveLa();
  }

  Future<void> _saveLa() =>
      native.kvSet('la_pending', _la.isEmpty ? null : jsonEncode(_la));

  Future<void> _savePending() =>
      native.kvSet('pending', _pending.isEmpty ? null : jsonEncode(_pending));

  static Map<String, dynamic> _decodeMap(String? s) {
    if (s == null) return {};
    try {
      final j = jsonDecode(s);
      return j is Map ? j.map((k, v) => MapEntry('$k', v)) : {};
    } catch (_) {
      return {};
    }
  }

  static Map<String, String> _decodeStrMap(String? s) =>
      _decodeMap(s).map((k, v) => MapEntry(k, '$v'))
        ..removeWhere((k, v) => v == 'null');
}
