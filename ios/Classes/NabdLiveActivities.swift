// Nabd Live Activities (iOS 16.1+): reports the APNs tokens ActivityKit gives, so the app's server can start, update and
// end its Live Activities through Nabd. The widget and the attributes type stay the app's own.
//
//   // AppDelegate, didFinishLaunching (after GeneratedPluginRegistrant):
//   if #available(iOS 16.1, *) {
//     NabdLiveActivities.setup(OrderAttributes.self) { $0.attributes.orderId }   // your type, your id
//   }
//
// What it reports (Dart sends it with the device credential, and retries when offline):
//   - the push-to-start token for the type (iOS 17.2+), whenever iOS gives a new one;
//   - each running activity's update token, under the id the closure returns (the id your server uses);
//   - the end of an activity (ended or dismissed on the phone), so the server stops sending to it.
// It only observes: activities started by the app, by another SDK, or by a push are all seen the same way.
//
// stop() / resume() (1.3.1; from Dart: Nabd.stopLiveActivities / Nabd.resumeLiveActivities): a phone handed back to
// another push service stops reporting at once, also across launches (kept in Nabd's store). resume() reports the
// newest tokens again.
import ActivityKit
import Foundation

@available(iOS 16.1, *)
public enum NabdLiveActivities {
  private static var watched = Set<String>()  // ActivityKit ids already observed
  private static var types = Set<String>()
  /// the newest token per queue key ("s:<type>" / "a:<activity id>"), so resume() can report them again
  private static var latest: [String: [String: Any]] = [:]
  private static let lock = NSLock()

  /// Call once per attributes type at launch. `id` gives the activity id your server addresses it by.
  public static func setup<T: ActivityAttributes>(_ type: T.Type, id: @escaping (Activity<T>) -> String) {
    let typeName = String(describing: T.self)
    lock.lock()
    let fresh = types.insert(typeName).inserted
    lock.unlock()
    guard fresh else { return }
    if #available(iOS 17.2, *) {
      Task {
        for await data in Activity<T>.pushToStartTokenUpdates {
          report(["kind": "start", "activity_type": typeName, "token": hex(data)], key: "s:\(typeName)")
        }
      }
    }
    for a in Activity<T>.activities { observe(a, typeName, id) }
    Task {
      for await a in Activity<T>.activityUpdates { observe(a, typeName, id) }
    }
  }

  /// Stops reporting (and drops what was not sent yet). The server side is cleared from Dart (Nabd.stopLiveActivities).
  public static func stop() {
    NabdLaQueue.setStopped(true)
  }

  /// Reports again, starting with the newest tokens seen in this launch.
  public static func resume() {
    NabdLaQueue.setStopped(false)
    lock.lock()
    let all = latest
    lock.unlock()
    for (k, item) in all { NabdLaQueue.put(item, key: k) }
  }

  private static func observe<T: ActivityAttributes>(_ a: Activity<T>, _ typeName: String, _ id: @escaping (Activity<T>) -> String) {
    lock.lock()
    let fresh = watched.insert(a.id).inserted
    lock.unlock()
    guard fresh else { return }
    let aid = id(a)
    guard !aid.isEmpty else { return }
    if let t = a.pushToken {
      report(["kind": "activity", "activity_id": aid, "activity_type": typeName, "token": hex(t)], key: "a:\(aid)")
    }
    Task {
      for await t in a.pushTokenUpdates {
        report(["kind": "activity", "activity_id": aid, "activity_type": typeName, "token": hex(t)], key: "a:\(aid)")
      }
    }
    Task {
      for await st in a.activityStateUpdates where st == .ended || st == .dismissed {
        report(["kind": "activity", "activity_id": aid, "activity_type": typeName, "token": NSNull()], key: "a:\(aid)")
        break
      }
    }
  }

  private static func report(_ item: [String: Any], key: String) {
    lock.lock()
    if item["token"] is NSNull { latest.removeValue(forKey: key) } else { latest[key] = item }
    lock.unlock()
    NabdLaQueue.put(item, key: key)  // dropped while stopped
  }

  private static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
}

/// Tokens waiting for Dart to send them. Kept in Nabd's own store (not backed up), newest per key wins, and handed to
/// Dart once (laTake): Dart keeps what it could not send yet in its own queue. Nothing is queued while stopped.
enum NabdLaQueue {
  private static let key = "la_queue"
  private static let stoppedKey = "la_stopped"
  private static let lock = NSLock()
  static var notify: (() -> Void)?

  static var stopped: Bool { NabdFileStore.shared.get(stoppedKey) == "1" }

  static func setStopped(_ on: Bool) {
    lock.lock()
    NabdFileStore.shared.set(stoppedKey, on ? "1" : nil)
    if on { NabdFileStore.shared.set(key, nil) }
    lock.unlock()
  }

  static func put(_ item: [String: Any], key k: String) {
    lock.lock()
    if stopped {
      lock.unlock()
      return
    }
    var q = read()
    q[k] = item
    write(q)
    lock.unlock()
    DispatchQueue.main.async { notify?() }
  }

  static func take() -> [[String: Any]] {
    lock.lock()
    defer { lock.unlock() }
    let q = read()
    if !q.isEmpty { NabdFileStore.shared.set(key, nil) }
    return Array(q.values)
  }

  private static func read() -> [String: [String: Any]] {
    guard let s = NabdFileStore.shared.get(key), let d = s.data(using: .utf8),
      let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: [String: Any]]
    else { return [:] }
    return o
  }

  private static func write(_ q: [String: [String: Any]]) {
    guard let d = try? JSONSerialization.data(withJSONObject: q), let s = String(data: d, encoding: .utf8) else { return }
    NabdFileStore.shared.set(key, s)
  }
}
