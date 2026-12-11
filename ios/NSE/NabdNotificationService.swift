// nabd_flutter 1.2.0 (tag nabd_flutter-v1.2.0). An app keeps its copy of this file identical to this version.
// Nabd Notification Service Extension. Copy this ONE file (and PrivacyInfo.xcprivacy next to it) into your app's
// Notification Service Extension target and make the extension's class inherit from it:
//
//     class NotificationService: NabdNotificationService {}
//
// It adds the picture, the buttons with their own titles, the badge count, and tells Nabd the push was delivered.
// Both the app and the extension need the same App Group, named in BOTH Info.plist files under NabdAppGroup.
// No other code, no Flutter, no third-party pods.
import UserNotifications

open class NabdNotificationService: UNNotificationServiceExtension {
  /// Every change to the content and the final hand-over happen on this queue, so the system's time-out and a late
  /// download never touch the content at the same time.
  private let q = DispatchQueue(label: "nabd.nse")
  private var handler: ((UNNotificationContent) -> Void)?
  private var content: UNMutableNotificationContent?
  private var finished = false

  /// One extension process can handle several pushes at once: categories are read-modified-written under this lock.
  private static let categoriesLock = NSLock()
  private static let maxImageBytes: Int64 = 10_000_000

  override open func didReceive(
    _ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
  ) {
    let best = (request.content.mutableCopy() as? UNMutableNotificationContent) ?? UNMutableNotificationContent()
    q.sync {
      // iOS may hand one extension object several pushes, one after the other: each starts fresh
      handler = contentHandler
      content = best
      finished = false
    }
    guard let nabd = request.content.userInfo["nabd"] as? [String: Any] else { return finish() }
    let group = DispatchGroup()
    let shared = Self.shared()

    // delivered receipt
    if let r = nabd["r"] as? String, let appId = shared?.string(forKey: "nabd.appId"),
      let ep = shared?.string(forKey: "nabd.endpoint"), let url = URL(string: ep)?.appendingPathComponent("v1/sdk/receipts")
    {
      var req = URLRequest(url: url, timeoutInterval: 8)
      req.httpMethod = "POST"
      req.setValue("application/json", forHTTPHeaderField: "Content-Type")
      req.httpBody = try? JSONSerialization.data(withJSONObject: ["app_id": appId, "items": [["r": r, "e": "delivered"]]])
      group.enter()
      URLSession.shared.dataTask(with: req) { _, _, _ in group.leave() }.resume()
    }

    // badge: Nabd's count lives in the App Group; «set» comes in aps.badge, «inc» in nabd.bi
    if let d = shared {
      if let set = (request.content.userInfo["aps"] as? [String: Any])?["badge"] as? Int {
        d.set(set, forKey: "nabd.badge")
      } else if let inc = nabd["bi"] as? Int {
        let n = max(0, d.integer(forKey: "nabd.badge") + inc)
        d.set(n, forKey: "nabd.badge")
        q.sync { best.badge = NSNumber(value: n) }
      }
    }

    // buttons: one category per message, so each push shows its own button titles
    if let buttons = nabd["b"] as? [[String: Any]], !buttons.isEmpty, let m = nabd["m"] as? String {
      let id = "nabd_m_\(m)"
      let actions = buttons.prefix(3).compactMap { b -> UNNotificationAction? in
        guard let bid = b["id"] as? String, let t = b["t"] as? String, !t.isEmpty else { return nil }
        return UNNotificationAction(identifier: bid, title: t, options: [.foreground])
      }
      if !actions.isEmpty {
        group.enter()
        DispatchQueue.global().async {
          if Self.addCategory(id: id, actions: actions, shared: shared) {
            self.q.sync { best.categoryIdentifier = id }
          }
          // the system registers categories asynchronously: give it a moment before showing
          DispatchQueue.global().asyncAfter(deadline: .now() + 0.4) { group.leave() }
        }
      }
    }

    // picture
    if let s = nabd["i"] as? String, let url = URL(string: s), url.scheme == "https" {
      group.enter()
      Self.attachment(url) { a in
        if let a = a { self.q.sync { best.attachments = [a] } }
        group.leave()
      }
    }

    group.notify(queue: .global()) { self.finish() }
  }

  override open func serviceExtensionTimeWillExpire() { finish() }

  private func finish() {
    q.sync {
      guard !finished, let h = handler, let c = content else { return }
      finished = true
      h(c)
    }
  }

  private static func shared() -> UserDefaults? {
    guard let g = Bundle.main.object(forInfoDictionaryKey: "NabdAppGroup") as? String, !g.isEmpty else { return nil }
    return UserDefaults(suiteName: g)
  }

  /// Adds this message's category, keeping the app's own categories and the 30 most recent Nabd ones. Blocking:
  /// serialised so two pushes never overwrite each other's buttons.
  @discardableResult
  private static func addCategory(id: String, actions: [UNNotificationAction], shared: UserDefaults?) -> Bool {
    categoriesLock.lock()
    defer { categoriesLock.unlock() }
    let center = UNUserNotificationCenter.current()
    let sem = DispatchSemaphore(value: 0)
    let box = CategoriesBox()
    center.getNotificationCategories { e in
      box.set(e)
      sem.signal()
    }
    // no answer in time: leave the categories alone rather than replace the app's own with Nabd's only
    guard sem.wait(timeout: .now() + 2) == .success, let existing = box.get() else { return false }
    var recent = shared?.stringArray(forKey: "nabd.categories") ?? []
    recent.removeAll { $0 == id }
    recent.append(id)
    if recent.count > 30 { recent.removeFirst(recent.count - 30) }
    shared?.set(recent, forKey: "nabd.categories")
    let keepIds = Set(recent)
    var keep = existing.filter { !$0.identifier.hasPrefix("nabd_m_") || (keepIds.contains($0.identifier) && $0.identifier != id) }
    keep.insert(UNNotificationCategory(identifier: id, actions: actions, intentIdentifiers: [], options: []))
    center.setNotificationCategories(keep)
    return true
  }

  /// Downloads the picture (https, 10 MB at most, JPEG / PNG / GIF / HEIC) into a temp file iOS can attach.
  private static func attachment(_ url: URL, done: @escaping (UNNotificationAttachment?) -> Void) {
    let task = URLSession.shared.downloadTask(with: URLRequest(url: url, timeoutInterval: 15)) { file, res, _ in
      guard let file = file, let http = res as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return done(nil) }
      // the real size on disk (Content-Length may be missing)
      let size = ((try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? NSNumber)?.int64Value ?? 0
      guard size > 0, size <= maxImageBytes else { return done(nil) }
      let ext: String
      switch (http.mimeType ?? "").lowercased() {
      case "image/png": ext = "png"
      case "image/gif": ext = "gif"
      case "image/heic", "image/heif": ext = "heic"
      case "image/jpeg", "image/jpg": ext = "jpg"
      default: return done(nil)  // e.g. WebP: iOS cannot attach it
      }
      let dest = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "." + ext)
      do {
        try FileManager.default.moveItem(at: file, to: dest)
        done(try UNNotificationAttachment(identifier: "nabd-image", url: dest, options: nil))
      } catch {
        done(nil)
      }
    }
    task.resume()
  }
}

/// The categories read by the system's callback, handed over under a lock (the callback may come late).
private final class CategoriesBox {
  private let lock = NSLock()
  private var value: Set<UNNotificationCategory>?
  func set(_ v: Set<UNNotificationCategory>) {
    lock.lock()
    value = v
    lock.unlock()
  }
  func get() -> Set<UNNotificationCategory>? {
    lock.lock()
    defer { lock.unlock() }
    return value
  }
}
