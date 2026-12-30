// apps/ios-trial/Common/Store.swift
import Foundation
import Security

/// What the app and its two extensions share: by the app group when the
/// installer kept it, else by a shared keychain group. Which of them works
/// is one of the questions.
enum Store {
  /// What this copy was signed with (its own provisioning file).
  static let rights: [String: Any] = {
    // An extension's bundle has its own file; else the app's, two folders up.
    var at = Bundle.main.bundleURL
    for _ in 0..<3 {
      if let d = try? Data(contentsOf: at.appendingPathComponent("embedded.mobileprovision")),
         let a = d.range(of: Data("<?xml".utf8)), let b = d.range(of: Data("</plist>".utf8)),
         let p = try? PropertyListSerialization.propertyList(from: d[a.lowerBound..<b.upperBound], format: nil) as? [String: Any],
         let e = p["Entitlements"] as? [String: Any] { return e }
      at.deleteLastPathComponent()
    }
    return [:]
  }()

  static let groups: [String] = (rights["com.apple.security.application-groups"] as? [String] ?? []) + ["group.com.lixuedenon.kntrial"]

  static let folder: URL? = groups.lazy.compactMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }.first

  static var team: String? {
    (rights["com.apple.developer.team-identifier"] as? String) ?? (rights["application-identifier"] as? String)?.split(separator: ".").first.map(String.init)
  }

  // Keychain: a few hundred bytes are enough for the address and the log.
  private static func query(_ key: String) -> [String: Any]? {
    guard let team else { return nil }
    return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "kntrial", kSecAttrAccount as String: key,
            kSecAttrAccessGroup as String: "\(team).com.lixuedenon.kntrial.shared"]
  }

  @discardableResult static func chainSet(_ key: String, _ v: String) -> OSStatus {
    guard var q = query(key) else { return errSecNotAvailable }
    let new: [String: Any] = [kSecValueData as String: Data(v.utf8), kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
    let s = SecItemUpdate(q as CFDictionary, new as CFDictionary)
    if s != errSecItemNotFound { return s }
    q.merge(new) { _, b in b }
    return SecItemAdd(q as CFDictionary, nil)
  }

  static func chainGet(_ key: String) -> String? {
    guard var q = query(key) else { return nil }
    q[kSecReturnData as String] = true
    var r: CFTypeRef?
    return SecItemCopyMatching(q as CFDictionary, &r) == errSecSuccess ? (r as? Data).flatMap { String(data: $0, encoding: .utf8) } : nil
  }

  static func get(_ key: String) -> String? {
    if let f = folder, let s = try? String(contentsOf: f.appendingPathComponent(key), encoding: .utf8) { return s }
    return chainGet(key) ?? UserDefaults.standard.string(forKey: key)
  }

  static func set(_ key: String, _ v: String) {
    if let f = folder { try? v.write(to: f.appendingPathComponent(key), atomically: true, encoding: .utf8) }
    chainSet(key, v)
    UserDefaults.standard.set(v, forKey: key)
  }

  /// One line in [who]'s own log (each program writes only its own).
  static func log(_ who: String, _ text: String) {
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm:ss"
    let lines = ((get("log-\(who)") ?? "").split(separator: "\n").map(String.init) + ["\(f.string(from: Date())) [\(who)] \(text)"]).suffix(60)
    set("log-\(who)", lines.joined(separator: "\n"))
  }

  static var logs: String {
    ["app", "share", "upload"].compactMap { get("log-\($0)") }.flatMap { $0.split(separator: "\n").map(String.init) }.sorted().joined(separator: "\n")
  }

  /// http://<address>:53999/<path>
  static func url(_ path: String) -> URL? {
    let a = pc
    guard !a.isEmpty else { return nil }
    return URL(string: "http://\(a.contains(":") ? a : "\(a):53999")/\(path)")
  }

  static var pc: String {
    let typed = (get("pc") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    return typed.isEmpty ? (Bundle.main.object(forInfoDictionaryKey: "KNPC") as? String ?? "") : typed
  }

  /// [text] into the PC's window, waited for (a few seconds at most).
  static func tell(_ who: String, _ text: String) {
    log(who, text)
    guard let u = url("log") else { return }
    var r = URLRequest(url: u, timeoutInterval: 6)
    r.httpMethod = "POST"
    let done = DispatchSemaphore(value: 0)
    URLSession.shared.uploadTask(with: r, from: Data("[\(who)] \(text)".utf8)) { _, _, _ in done.signal() }.resume()
    _ = done.wait(timeout: .now() + 7)
  }

  /// A pasteboard of ours, not the one of copy and paste.
  static let board = "com.lixuedenon.kntrial.hand"

  static func why(_ e: Error) -> String {
    let n = e as NSError
    return "\(n.domain) \(n.code) \(n.localizedDescription)"
  }
}
