// Nabd for iOS: the APNs token, the permission, opens and buttons, receipts for opens, and storage.
// Images, buttons' titles, the badge count and the «delivered» receipt are done by the Notification Service
// Extension (ios/NSE/NabdNotificationService.swift, copied into the app's extension target).
import Flutter
import Security
import UIKit
import UserNotifications

public class NabdPlugin: NSObject, FlutterPlugin {
  private var channel: FlutterMethodChannel?
  /// Only a token iOS gave in THIS run: a token restored from a backup belongs to another phone.
  private var token: String?
  fileprivate var showInForeground = true
  private var dartReady = false
  private var pendingOpens: [[String: Any]] = []
  private let center = NabdCenterDelegate.shared
  private let store = NabdFileStore.shared

  public static func register(with registrar: FlutterPluginRegistrar) {
    let ch = FlutterMethodChannel(name: "nabd", binaryMessenger: registrar.messenger())
    let p = NabdPlugin()
    p.channel = ch
    p.center.plugin = p
    p.pendingOpens.append(contentsOf: NabdCenterDelegate.takeEarlyOpens())  // a tap handled before the engine existed
    registrar.addMethodCallDelegate(p, channel: ch)
    // a new Live Activity token (NabdLiveActivities): ask Dart to sync, which sends it
    NabdLaQueue.notify = { [weak p] in p?.channel?.invokeMethod("token", arguments: nil) }
    registrar.addApplicationDelegate(p)  // for the APNs token only
    // The notification delegate is a separate object that Flutter does not know about, so the app delegate can
    // never route a notification back to us (no loop). Becoming it at launch keeps the tap that opened the app.
    // An app that runs another push SDK next to Nabd sets Info.plist NabdDeferDelegate = YES: on a phone
    // where Nabd never started (no saved config: first launch of this build, or the app's switch kept it off), Nabd
    // becomes the delegate only when Dart calls Nabd.init, so that phone keeps the other SDK's path exactly as it was.
    // Once Nabd has started on this phone (a saved config, kept even when the app's remote switch later turns Nabd
    // off), a Nabd push can be waiting to be tapped: Nabd is the delegate from launch on (the other SDK's own pushes
    // still go its way, handled once: see NabdCenterDelegate). A scene-based app registers plugins after launching
    // ends: it also calls prepareAtLaunch() in didFinishLaunching and handleLaunch(_:) in scene(_:willConnectTo:).
    if !NabdPlugin.deferDelegate || NabdShared.hasConfig() { p.center.install() }
  }

  /// For an app whose plugins register after launching ends (UIScene + implicit engine): call it in
  /// application(_:didFinishLaunchingWithOptions:) so the delegate is in place before iOS hands over a launch tap.
  public static func prepareAtLaunch() {
    if !deferDelegate || NabdShared.hasConfig() { NabdCenterDelegate.shared.install() }
  }

  /// For a scene-based app: pass connectionOptions.notificationResponse from scene(_:willConnectTo:options:).
  /// A Nabd push is opened once (a response the delegate also gets is not opened twice); anything else is ignored.
  public static func handleLaunch(_ response: UNNotificationResponse?) {
    guard let r = response, r.notification.request.content.userInfo["nabd"] is [String: Any] else { return }
    NabdCenterDelegate.shared.open(r)
  }

  static var deferDelegate: Bool { Bundle.main.object(forInfoDictionaryKey: "NabdDeferDelegate") as? Bool ?? false }

  // MARK: - Dart calls

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "configure":
      if let appId = args["appId"] as? String, let endpoint = args["endpoint"] as? String {
        NabdShared.saveConfig(appId: appId, endpoint: endpoint)
      }
      showInForeground = args["showInForeground"] as? Bool ?? true
      if NabdPlugin.deferDelegate { center.install() }  // main thread (method channel); idempotent
      DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
      result(nil)
    case "deviceInfo":
      permission { p in
        result([
          "platform": "ios",
          "token": self.token as Any,
          "apns_env": NabdShared.apnsEnvironment(),
          "permission": p,
          "locale": Locale.preferredLanguages.first ?? "en",
          "timezone": TimeZone.current.identifier,
          "app_version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
          "os_version": UIDevice.current.systemVersion,
          "model": NabdShared.model(),
        ])
      }
    case "requestPermission":
      UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
        DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() }
        self.permission { p in result(p) }
      }
    case "kvGet":
      result(store.get(args["key"] as? String ?? ""))
    case "kvSet":
      store.set(args["key"] as? String ?? "", args["value"] as? String)
      result(nil)
    case "secretGet":
      result(Keychain.get())
    case "secretSet":
      Keychain.set(args["value"] as? String)
      result(nil)
    case "clearBadge":
      NabdShared.group()?.set(0, forKey: "nabd.badge")
      DispatchQueue.main.async {
        if #available(iOS 16.0, *) {
          UNUserNotificationCenter.current().setBadgeCount(0)
        } else {
          UIApplication.shared.applicationIconBadgeNumber = 0
        }
        result(nil)
      }
    case "laTake":
      result(NabdLaQueue.take())
    case "laSetEnabled":
      let on = args["on"] as? Bool ?? true
      if #available(iOS 16.1, *) {
        if on { NabdLiveActivities.resume() } else { NabdLiveActivities.stop() }
      } else {
        NabdLaQueue.setStopped(!on)
      }
      result(nil)
    case "drainOpened":
      dartReady = true
      let l = pendingOpens
      pendingOpens = []
      result(l)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func permission(_ done: @escaping (String) -> Void) {
    UNUserNotificationCenter.current().getNotificationSettings { s in
      let p: String
      switch s.authorizationStatus {
      case .authorized, .ephemeral: p = "granted"
      case .provisional: p = "provisional"
      case .notDetermined: p = "not_asked"
      default: p = "denied"
      }
      DispatchQueue.main.async { done(p) }
    }
  }

  /// A Nabd push shown (or kept quiet) while the app is open: Dart's Nabd.onReceived. Not kept for later.
  fileprivate func received(_ info: [String: Any]) {
    if dartReady, let ch = channel { ch.invokeMethod("received", arguments: info) }
  }

  fileprivate func opened(_ open: [String: Any]) {
    if dartReady, let ch = channel {
      ch.invokeMethod("opened", arguments: open)
    } else {
      pendingOpens.append(open)
    }
  }

  // MARK: - App delegate

  public func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
    let changed = hex != token
    token = hex
    if changed { channel?.invokeMethod("token", arguments: nil) }
  }

  public func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
    NSLog("[Nabd] APNs registration failed: %@", error.localizedDescription)
  }
}

/// The UNUserNotificationCenter delegate. Nabd notifications are handled here; any other notification goes to the
/// delegate that was there before (held strongly: it may be owned by nobody else).
final class NabdCenterDelegate: NSObject, UNUserNotificationCenterDelegate {
  static let shared = NabdCenterDelegate()
  weak var plugin: NabdPlugin?
  /// taps handled before any plugin instance existed (launch), handed to the first one that registers
  private static var earlyOpens: [[String: Any]] = []
  /// message id + action of every tap opened in this run: the same response from two paths opens once
  private static var openedKeys = Set<String>()
  static func takeEarlyOpens() -> [[String: Any]] {
    let l = earlyOpens
    earlyOpens = []
    return l
  }
  private var previous: UNUserNotificationCenterDelegate?

  // Another push SDK that swizzles the delegate it is given (some do, on setDelegate:) puts its own code in
  // front of OUR methods: it has already handled its notification when our method runs. Handing that notification to
  // the previous delegate as well (also swizzled by it) made it handle it twice. Our own implementations are kept
  // here, before we become the delegate, so a swizzle is visible.
  private static let willPresentSel = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))
  private static let didReceiveSel = #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))
  private static let ownWillPresent = class_getMethodImplementation(NabdCenterDelegate.self, willPresentSel)
  private static let ownDidReceive = class_getMethodImplementation(NabdCenterDelegate.self, didReceiveSel)
  /// Looked up on the object's real class, so an SDK that swaps in a dynamic subclass of this object (isa-swizzle) is
  /// seen as well as one that replaces the method on our class.
  private func swizzled(_ sel: Selector, _ own: IMP?) -> Bool {
    guard let own = own, let cls = object_getClass(self) else { return false }
    return class_getMethodImplementation(cls, sel) != own
  }

  func install() {
    let c = UNUserNotificationCenter.current()
    if c.delegate === self { return }
    _ = (NabdCenterDelegate.ownWillPresent, NabdCenterDelegate.ownDidReceive)  // read before the swap below
    if let d = c.delegate, !(d is NabdCenterDelegate) { previous = d }
    c.delegate = self
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    guard let nabd = notification.request.content.userInfo["nabd"] as? [String: Any] else {
      if swizzled(NabdCenterDelegate.willPresentSel, NabdCenterDelegate.ownWillPresent) {
        // the SDK in front of us already handled it: show it as that SDK asked (it reached us = not suppressed)
        return completionHandler(UNNotificationPresentationOptions(rawValue: 7))  // badge | sound | alert
      }
      if let d = previous, d.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
        d.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
      } else {
        completionHandler([])
      }
      return
    }
    // shown while the app is open: delivered (Nabd ignores the repeat when the extension already said so)
    if let r = nabd["r"] as? String { NabdShared.receipt(r, "delivered") }
    var got: [String: Any] = ["m": nabd["m"] as? String ?? ""]
    if let d = nabd["d"] { got["d"] = d }
    plugin?.received(got)
    if plugin?.showInForeground == false { return completionHandler([]) }
    if #available(iOS 14.0, *) {
      completionHandler([.banner, .list, .sound, .badge])
    } else {
      completionHandler([.alert, .sound, .badge])
    }
  }

  func userNotificationCenter(
    _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let info = response.notification.request.content.userInfo
    guard info["nabd"] is [String: Any] else {
      if swizzled(NabdCenterDelegate.didReceiveSel, NabdCenterDelegate.ownDidReceive) {
        return completionHandler()  // the SDK in front of us already opened it
      }
      if let d = previous,
        d.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:)))
      {
        d.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
      } else {
        completionHandler()
      }
      return
    }
    open(response)
    completionHandler()
  }

  /// A tap (or button) on a Nabd push: receipt + the open event (once per message and action in this run).
  func open(_ response: UNNotificationResponse) {
    guard let nabd = response.notification.request.content.userInfo["nabd"] as? [String: Any] else { return }
    if response.actionIdentifier == UNNotificationDismissActionIdentifier { return }
    let key = "\(response.notification.request.identifier)|\(response.actionIdentifier)"
    if NabdCenterDelegate.openedKeys.contains(key) { return }
    NabdCenterDelegate.openedKeys.insert(key)
    let action = response.actionIdentifier == UNNotificationDefaultActionIdentifier ? nil : response.actionIdentifier
    var url = nabd["u"] as? String
    if let a = action, let buttons = nabd["b"] as? [[String: Any]],
      let b = buttons.first(where: { ($0["id"] as? String) == a }), let bu = b["u"] as? String
    {
      url = bu
    }
    if let r = nabd["r"] as? String { NabdShared.receipt(r, "opened") }
    var ev: [String: Any] = ["m": nabd["m"] as? String ?? ""]
    if let url = url { ev["u"] = url }
    if let d = nabd["d"] { ev["d"] = d }
    if let a = action { ev["action"] = a }
    if let p = plugin { p.opened(ev) } else { NabdCenterDelegate.earlyOpens.append(ev) }
  }

  func userNotificationCenter(_ center: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) {
    if let d = previous, d.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:openSettingsFor:))) {
      d.userNotificationCenter?(center, openSettingsFor: notification)
    }
  }
}

/// Nabd's own small store: a JSON file in Application Support marked «not backed up», so a backup restored on another
/// iPhone does not carry this phone's device id, link or queue (the secret is in the Keychain, this device only).
final class NabdFileStore {
  static let shared = NabdFileStore()
  private let lock = NSLock()
  private var cache: [String: String]?
  private lazy var url: URL = {
    let dir = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
      ?? FileManager.default.temporaryDirectory
    var u = dir.appendingPathComponent("nabd", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    var v = URLResourceValues()
    v.isExcludedFromBackup = true
    try? u.setResourceValues(v)
    return u.appendingPathComponent("store.json")
  }()

  /// nil when the file exists but cannot be read now (e.g. file protection before the first unlock): never cached,
  /// and never overwritten, so a passing error cannot wipe the device id, link and queue.
  private func all() -> [String: String]? {
    if let c = cache { return c }
    guard FileManager.default.fileExists(atPath: url.path) else {
      cache = [:]
      return [:]
    }
    guard let d = try? Data(contentsOf: url), let c = (try? JSONSerialization.jsonObject(with: d)) as? [String: String] else {
      return nil
    }
    cache = c
    return c
  }

  func get(_ k: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return all()?[k]
  }

  func set(_ k: String, _ v: String?) {
    lock.lock()
    defer { lock.unlock() }
    guard var c = all() else {
      NSLog("[Nabd] storage not readable yet; change to %@ not saved", k)
      return
    }
    c[k] = v
    cache = c
    if let d = try? JSONSerialization.data(withJSONObject: c) { try? d.write(to: url, options: .atomic) }
  }
}

/// Things the plugin and the extension both need. (The extension has its own copy: it cannot link Flutter.)
enum NabdShared {
  /// The App Group shared with the Notification Service Extension (Info.plist key NabdAppGroup).
  static func group() -> UserDefaults? {
    guard let g = Bundle.main.object(forInfoDictionaryKey: "NabdAppGroup") as? String, !g.isEmpty else { return nil }
    return UserDefaults(suiteName: g)
  }

  /// Nabd was started on this phone before (Dart called configure at least once).
  static func hasConfig() -> Bool { UserDefaults.standard.string(forKey: "nabd.appId") != nil }

  static func saveConfig(appId: String, endpoint: String) {
    for d in [UserDefaults.standard, group()].compactMap({ $0 }) {
      d.set(appId, forKey: "nabd.appId")
      d.set(endpoint, forKey: "nabd.endpoint")
    }
  }

  /// POST /v1/sdk/receipts, also when the app is about to be suspended (a background task keeps it alive).
  static func receipt(_ ref: String, _ event: String) {
    let d = UserDefaults.standard
    guard let appId = d.string(forKey: "nabd.appId"), let ep = d.string(forKey: "nabd.endpoint"),
      let url = URL(string: ep)?.appendingPathComponent("v1/sdk/receipts")
    else { return }
    var req = URLRequest(url: url, timeoutInterval: 15)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.httpBody = try? JSONSerialization.data(withJSONObject: ["app_id": appId, "items": [["r": ref, "e": event]]])
    var task: UIBackgroundTaskIdentifier = .invalid
    task = UIApplication.shared.beginBackgroundTask {
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    URLSession.shared.dataTask(with: req) { _, _, _ in
      DispatchQueue.main.async {
        if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        task = .invalid
      }
    }.resume()
  }

  /// "sandbox" for development-signed builds (Xcode runs), "production" for TestFlight and the App Store.
  static func apnsEnvironment() -> String {
    #if targetEnvironment(simulator)
      return "sandbox"  // simulator tokens are always sandbox
    #else
    guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
      let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
      let text = String(data: data, encoding: .isoLatin1),
      let start = text.range(of: "<plist"), let end = text.range(of: "</plist>")
    else { return "production" }
    let plist = Data(text[start.lowerBound..<end.upperBound].utf8)
    guard let obj = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil) as? [String: Any],
      let ent = obj["Entitlements"] as? [String: Any]
    else { return "production" }
    return (ent["aps-environment"] as? String) == "development" ? "sandbox" : "production"
    #endif
  }

  /// e.g. "iPhone17,1" (the simulator reports the model it simulates)
  static func model() -> String {
    if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
    var u = utsname()
    uname(&u)
    return withUnsafeBytes(of: &u.machine) { b in String(decoding: b.prefix(while: { $0 != 0 }), as: UTF8.self) }
  }
}

/// The device secret, in the Keychain (this device only, readable after the first unlock).
enum Keychain {
  private static let base: [String: Any] = [
    kSecClass as String: kSecClassGenericPassword,
    kSecAttrService as String: "nabd",
    kSecAttrAccount as String: "device_secret",
  ]

  static func get() -> String? {
    var q = base
    q[kSecReturnData as String] = true
    q[kSecMatchLimit as String] = kSecMatchLimitOne
    var out: AnyObject?
    guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
    return String(data: d, encoding: .utf8)
  }

  static func set(_ v: String?) {
    SecItemDelete(base as CFDictionary)
    guard let v = v else { return }
    var q = base
    q[kSecValueData as String] = Data(v.utf8)
    q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    SecItemAdd(q as CFDictionary, nil)
  }
}
