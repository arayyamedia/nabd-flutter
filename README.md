# nabd_flutter

[![pub package](https://img.shields.io/pub/v/nabd_flutter.svg)](https://pub.dev/packages/nabd_flutter)
[![CI](https://github.com/arayyamedia/nabd-flutter/actions/workflows/ci.yml/badge.svg)](https://github.com/arayyamedia/nabd-flutter/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)

Push notifications from **[Nabd](https://trynabd.com)** (نبض) for Flutter apps. iPhone uses APNs directly. Android uses FCM only to carry the message: Nabd draws the notification itself and reports delivery and opens.

What it does for you:
- registers the phone with Nabd, and again whenever the token, permission, language or app version changes (at least once a day);
- links the phone to your signed-in user, with a token your server signs;
- keeps tags until Nabd has them, even when the phone is offline or the app restarts;
- shows pictures and buttons with their own titles, keeps the badge count, and reports «delivered» and «opened»;
- passes taps to your code (`Nabd.onOpened`), including the tap that started the app.

It adds no analytics, no Firebase other than Messaging, and no tracking.

## Your first push in 5 minutes

1. Sign up at [trynabd.com](https://trynabd.com), press **New app**, and copy the **App ID**. Upload your Apple key (.p8) for iPhone and your Firebase service account for Android in **App settings**, and press **Test connection** on each.
2. Add the package and start it (section 1 below), run the app on a real phone and allow notifications.
3. Create a REST API key in the dashboard (**API keys**), then send:

```bash
curl -X POST https://push.trynabd.com/v1/apps/YOUR-APP-ID/messages \
  -H "Authorization: Key nbk_YOUR_KEY" -H "content-type: application/json" \
  -d '{"target":{"all":true},"title":{"en":"Hello"},"body":{"en":"My first push from Nabd"}}'
```

The dashboard's **Messages** page shows it sent, delivered and opened. Every field is in the [API reference](https://trynabd.com/docs/api-reference).

## 1. Install

```yaml
dependencies:
  nabd_flutter: ^1.4.1
```

```dart
import 'package:nabd_flutter/nabd_flutter.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Nabd.init(
    appId: 'YOUR-NABD-APP-ID',
    endpoint: 'https://push.trynabd.com',
    androidFirebase: const NabdAndroidFirebase(   // leave out if the app has google-services.json
      projectId: '…', appId: '1:…:android:…', apiKey: '…', senderId: '…',
    ),
  );
  runApp(const MyApp());
}
```

`init` does **not** show the permission prompt. Ask when it makes sense in your app:

```dart
final p = await Nabd.promptForPermission();   // granted | provisional | denied | notAsked
```

## 2. Users, tags, language

```dart
// after sign-in, and on each app start while signed in
await Nabd.login(user.id, user.nabdIdentityToken);   // token from YOUR server, see below
await Nabd.logout();                                  // on sign-out

await Nabd.setTags({'premium': '1', 'city': 'kw', 'old_tag': null});   // null removes a tag
// keys: 1-64 of A-Z a-z 0-9 _ . : -   values: 256 characters at most   200 tags per device (else ArgumentError)
await Nabd.setLanguage('ar');                         // 'ar' | 'en' (default: the phone's language)
await Nabd.setPushEnabled(false);                     // your own in-app switch
```

Tags set while nobody is signed in stay on the phone through the first login. Tags set for one person are dropped when another person logs in (or on logout): they never follow the next person.

`login` throws `NabdApiException` with `not_registered` when the phone has no push token yet, `not_sent` when Nabd could not be reached (it is retried while the token is valid), or `identity_*` when the token was refused. When Nabd needs a fresh login later (the device was re-registered, or a queued login expired), `Nabd.onLoginNeeded` fires: get a new identity token and call `login` again.

**Identity token.** Nabd links a phone to a user only with proof from your server. The token lasts 10 minutes and is signed with the app's identity secret, which is shown once in the dashboard when the app is created. See [Identity verification](https://trynabd.com/docs/api-reference) for the exact format and a 6-line Node example. Hand it to the app after sign-in (in your `/me` answer, for example). A refused token throws `NabdApiException` (`identity_expired`, `identity_bad_signature`, …).

## 3. Taps

```dart
Nabd.onOpened.listen((o) {
  // o.messageId, o.url (the message link or the pressed button's link), o.data (your custom data), o.actionId (button id)
  if (o.url != null) router.go(o.url!);
});
Nabd.clearBadge();   // when the person has seen what was new
```

`url` and `data` come from the message. Treat them like any link from outside the app: check them before you navigate.

## 4. iPhone setup (once per app)

1. **Signing & Capabilities** on the Runner target: add **Push Notifications**, and **App Groups** with a group such as `group.com.yourapp.nabd`.
2. **Notification Service Extension**: File → New → Target → *Notification Service Extension* (name it `NabdNSE`, deployment target the same as the app). Give it the same **App Group**.
3. Replace the extension's `NotificationService.swift` with this file, plus one line:
   - copy `ios/NSE/NabdNotificationService.swift` **and** `ios/NSE/PrivacyInfo.xcprivacy` from this package into the extension target (the privacy manifest is needed for App Store review);
   - `class NotificationService: NabdNotificationService {}`
4. In **both** `Info.plist` files (Runner and NabdNSE) add `NabdAppGroup` (String) = your group id.
5. In the Podfile, the extension needs nothing (it uses no pods).
6. The app's bundle id and the APNs key (.p8, Key ID, Team ID) go into the Nabd dashboard → App settings → iPhone. Press **Test connection** there.

Nabd becomes the app's notification delegate when the plugin loads, and hands every notification that is not from Nabd to the delegate that was there before. If your `AppDelegate` sets `UNUserNotificationCenter.current().delegate` itself, set it **before** `GeneratedPluginRegistrant.register`, not after.

**Another push SDK in the same app:** add `NabdDeferDelegate` (Boolean) = YES to the Runner `Info.plist`. Nabd then becomes the delegate only when `Nabd.init` runs, so a build where you never call `Nabd.init` (a remote switch off) keeps the other SDK's notification path exactly as before. The price: a Nabd tap that cold-starts the app reaches `onOpened` only if `Nabd.init` runs early in `main()`. If both SDKs use one extension, route in `didReceive` on the top-level `nabd` key and set that choice again for **every** request (iOS reuses the extension object).

Without the extension, pushes still arrive, but with no picture, no buttons, no badge count and no «delivered» receipt.

Development builds run from Xcode get **sandbox** tokens, while TestFlight and App Store builds get **production** tokens. The SDK reads this from the build and tells Nabd, so both work with the same key.

### Live Activities (optional, iOS 16.1+)

Your widget extension and your `ActivityAttributes` type stay yours. Add one line in the AppDelegate, after the plugins
are registered:

```swift
if #available(iOS 16.1, *) {
  NabdLiveActivities.setup(OrderAttributes.self) { $0.attributes.orderId }   // the id your server uses
}
```

Nabd then knows the push-to-start token (iOS 17.2+), every running activity's token, and when it ends. Your server starts,
updates and ends activities with `POST /v1/apps/:app/live-activities[/:activity_id]`
([API reference](https://trynabd.com/docs/api-reference)).

A phone that goes back to another push service: `await Nabd.stopLiveActivities()` (stops reporting, Nabd forgets its
tokens; true once Nabd confirmed). `Nabd.resumeLiveActivities()` turns it back on.

## 5. Android setup (once per app)

1. The Firebase project needs only **Cloud Messaging**. In the Nabd dashboard → App settings → Android, upload the project's **service account** JSON and press **Test connection**.
2. Pass the four values (`NabdAndroidFirebase`) to `Nabd.init`. They are public client ids from Firebase console → Project settings → Your apps, not secrets. If the app already has `google-services.json`, leave them out.
3. The notification icon must be a white, transparent PNG. Put it at `android/app/src/main/res/drawable/ic_stat_nabd.png` or name it in the manifest:
   ```xml
   <meta-data android:name="com.arayya.nabd.notification_icon" android:resource="@drawable/my_icon" />
   ```
   Otherwise the app icon is used, and it shows as a grey square on most phones.
4. Android 13+ asks for permission through `Nabd.promptForPermission()`. The plugin declares `POST_NOTIFICATIONS`.
5. Nabd owns the app's FCM service. **Do not add `firebase_messaging` or any other push SDK** to the same app: Android delivers FCM messages to only one service, so the others would lose pushes.

Device ids and secrets are stored where neither iCloud/iTunes nor Android backups reach. A phone restored from a backup registers as a new device rather than sharing the old phone's identity (or its push token).

## 6. What it stores

| Where | What |
|---|---|
| iOS Keychain (this device only) / Android no-backup file | the device secret |
| iOS Application Support file marked «not backed up» | Nabd device id, last sent fields, tags and logout waiting to be sent |
| iOS App Group and the app's own UserDefaults | app id and endpoint |
| iOS App Group | badge count, recent button sets (for the extension) |
| Android no-backup JSON file | Nabd device id, last sent fields, tags and logout waiting to be sent; the FCM token; app id, endpoint and the Firebase values you passed; whether the permission was asked; the badge count; one-time open codes of recent notifications |

## 7. Tests

```bash
flutter test                                  # Dart core against a fake Nabd (no phone)
cd example && flutter test integration_test --dart-define=NABD_APP_ID=<id> --dart-define=NABD_ENDPOINT=https://push.trynabd.com
```

The example and the integration test use `https://push.trynabd.com` unless you pass another `NABD_ENDPOINT`. `http://` endpoints (a Nabd server on your own machine) are accepted only in debug builds.

## Links

- Website and dashboard: https://trynabd.com
- Guides: https://trynabd.com/docs
- Changes: [CHANGELOG](CHANGELOG.md)
- Security reports: [SECURITY.md](SECURITY.md)
- Licence: MIT (see `LICENSE`)
