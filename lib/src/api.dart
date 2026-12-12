// The phone side of the Nabd API (https://trynabd.com/docs/api-reference). Plain dart:io, no extra packages.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// What a Nabd call answered when it was not a 2xx.
class NabdApiException implements Exception {
  NabdApiException(this.status, this.code, this.message);
  final int status;
  final String code;
  final String message;
  @override
  String toString() => 'NabdApiException($status $code: $message)';
}

/// A device's own credential, returned once by POST /v1/sdk/devices.
class DeviceCredential {
  const DeviceCredential(this.id, this.secret);
  final String id;
  final String secret;
  String get header => 'Device $id.$secret';
}

class RegisterResult {
  RegisterResult(this.deviceId, this.newSecret);
  final String deviceId;

  /// set when Nabd made a NEW credential (first registration, or the old one was not accepted):
  /// any login link and tags on the server were dropped, so the SDK logs in again.
  final String? newSecret;
}

class NabdApi {
  NabdApi(this.endpoint, this.appId, {HttpClient? client})
    : _http =
          client ??
          (HttpClient()..connectionTimeout = const Duration(seconds: 10));

  final Uri endpoint;
  final String appId;
  final HttpClient _http;
  static const _timeout = Duration(seconds: 20);

  Uri _u(String path) =>
      endpoint.resolve(path.startsWith('/') ? path.substring(1) : path);

  Future<Map<String, dynamic>> _call(
    String method,
    String path,
    Map<String, dynamic>? body, {
    String? auth,
  }) async {
    final req = await _http.openUrl(method, _u(path)).timeout(_timeout);
    req.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (auth != null) req.headers.set(HttpHeaders.authorizationHeader, auth);
    if (body != null) {
      final bytes = utf8.encode(jsonEncode(body));
      req.headers.contentType = ContentType.json;
      req.contentLength = bytes.length;
      req.add(bytes);
    }
    final res = await req.close().timeout(_timeout);
    final text = await res.transform(utf8.decoder).join().timeout(_timeout);
    Map<String, dynamic> json = const {};
    if (text.isNotEmpty) {
      try {
        final j = jsonDecode(text);
        if (j is Map<String, dynamic>) json = j;
      } catch (_) {}
    }
    if (res.statusCode < 200 || res.statusCode > 299) {
      final e = json['error'];
      throw NabdApiException(
        res.statusCode,
        e is Map
            ? '${e['code'] ?? 'http_${res.statusCode}'}'
            : 'http_${res.statusCode}',
        e is Map
            ? '${e['message'] ?? ''}'
            : text.length > 200
            ? text.substring(0, 200)
            : text,
      );
    }
    return json;
  }

  /// POST /v1/sdk/devices. With [proof] the same device keeps its login (200); without, or when the proof is not
  /// accepted, Nabd answers 201 with a new secret.
  Future<RegisterResult> register(
    Map<String, dynamic> fields,
    DeviceCredential? proof,
  ) async {
    final r = await _call('POST', '/v1/sdk/devices', {
      'app_id': appId,
      ...fields,
    }, auth: proof?.header);
    final id = r['device_id'];
    if (id is! String) {
      throw NabdApiException(
        0,
        'bad_answer',
        'Nabd did not return a device id.',
      );
    }
    final s = r['device_secret'];
    return RegisterResult(id, s is String && s.isNotEmpty ? s : null);
  }

  Future<void> update(DeviceCredential c, Map<String, dynamic> fields) => _call(
    'PATCH',
    '/v1/sdk/apps/$appId/devices/${c.id}',
    fields,
    auth: c.header,
  );

  Future<void> login(
    DeviceCredential c,
    String externalId,
    String identityToken,
  ) => _call('POST', '/v1/sdk/apps/$appId/devices/${c.id}/login', {
    'external_id': externalId,
    'identity_token': identityToken,
  }, auth: c.header);

  Future<void> logout(DeviceCredential c) => _call(
    'POST',
    '/v1/sdk/apps/$appId/devices/${c.id}/logout',
    const {},
    auth: c.header,
  );

  /// PUT /v1/sdk/apps/:app/devices/:id/live-activities: push-to-start and per-activity update tokens (iPhone).
  Future<void> liveActivities(
    DeviceCredential c,
    List<Map<String, dynamic>> items,
  ) => _call('PUT', '/v1/sdk/apps/$appId/devices/${c.id}/live-activities', {
    'items': items,
  }, auth: c.header);

  /// The phone stops Live Activities through Nabd: its start and activity tokens are forgotten there.
  Future<void> clearLiveActivities(DeviceCredential c) => _call(
    'DELETE',
    '/v1/sdk/apps/$appId/devices/${c.id}/live-activities',
    null,
    auth: c.header,
  );

  void close() => _http.close(force: true);
}
