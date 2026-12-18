## 1.4.1
- The default API address is now `https://push.trynabd.com` (the same Nabd service; apps that pass their own address are not affected).

## 1.4.0
- First public release on pub.dev, under the MIT licence.
- The README now installs from pub.dev and links to the guides on trynabd.com.
- Android: builds on AGP 9 with built-in Kotlin (Flutter 3.47+) and with it turned off, and still on AGP 8 apps
  (older Flutter). Tested on Flutter 3.50.3 and 3.41.6.
- The example app uses `package:material_ui` (Flutter 3.47+) and Gradle 9.5 / AGP 9.3.
- iOS: another push SDK that swaps the notification delegate for a dynamic subclass (isa-swizzle) is now detected
  too, so its own notifications are never handled twice.
- Android 13+: the notification permission is checked explicitly before drawing (Android lint MissingPermission).

## 1.3.1
- `Nabd.stopLiveActivities()`: stop reporting Live Activity tokens on this phone (also after a restart), drop what was not
  sent, and Nabd forgets this phone's tokens (start + running activities). Returns true when Nabd confirmed; otherwise
  it goes with the next sync. `Nabd.clearLiveActivities()` (forget on Nabd only) and `Nabd.resumeLiveActivities()`.
  Swift: `NabdLiveActivities.stop()` / `resume()`.

## 1.3.0
- iOS Live Activities: `NabdLiveActivities.setup(YourAttributes.self) { activity in "your-id" }` in the AppDelegate.
  Reports the push-to-start token (iOS 17.2+), each running activity's update token and its end, so your server can
  start / update / end activities through Nabd (`/v1/apps/:app/live-activities`). The app's widget and attributes type
  stay as they are.

## 1.2.0
- `Nabd.tagsSynced`: every tag change so far was accepted by Nabd (act only after Nabd knows a tag).
- iOS, scene-based apps: `NabdPlugin.prepareAtLaunch()` (didFinishLaunching) and `NabdPlugin.handleLaunch(_:)`
  (scene willConnectTo, connectionOptions.notificationResponse): the tap that launches the app reaches Nabd even when
  plugins register after launching ends. A tap is opened once per message and action.

## 1.1.0
- `Nabd.onReceived`: a Nabd push that arrives while the app is on screen (iOS and Android).
- `Nabd.reachable(externalId)`: Nabd can reach this phone for that user now (allowed, token accepted, linked).
- `Nabd.linkedExternalId`: who this phone is linked to.
- iOS, `NabdDeferDelegate`: once Nabd has started on a phone, it takes the notification delegate at launch, so a
  tap on a Nabd push that launches the app is not lost. Another SDK's own pushes are handled once (swizzle check).
- iOS extension: each push starts fresh (`finished` reset when iOS reuses the extension object).
- Saved state is loaded before any job (a sync during init used to drop the login on a cold start).

## 1.0.0

- First version: registration, login with identity token, tags, language, opens, iOS Notification Service Extension (picture, buttons, badge, delivered receipt), Android drawing of FCM data messages.
