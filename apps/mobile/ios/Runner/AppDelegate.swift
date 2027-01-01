// apps/mobile/ios/Runner/AppDelegate.swift
import AVFoundation
import BackgroundTasks
import Contacts
import CryptoKit
import EventKit
import Flutter
import LocalAuthentication
import Network
import PDFKit
import QuickLook
import QuickLookThumbnailing
import Photos
import UIKit
import UserNotifications
import Vision

// UIScene lifecycle (required by iOS 26+/Xcode 27). Plugins are registered on the
// implicit engine once it exists instead of in didFinishLaunching.
// Needs Flutter >= 3.38 — the iOS CI job builds with a newer Flutter than desktop.
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // BGTaskScheduler handlers must be registered during launch.
    if #available(iOS 26.0, *) {
      ContinuedTransfer.registerIfPermitted()
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let reg = engineBridge.pluginRegistry.registrar(forPlugin: "LocalRollDiag") {
      PermissionDiag.register(messenger: reg.messenger())
    }
    if let reg = engineBridge.pluginRegistry.registrar(forPlugin: "LocalRollBackground") {
      BackgroundTransfer.register(messenger: reg.messenger())
    }
    if let reg = engineBridge.pluginRegistry.registrar(forPlugin: "LocalRollPdf") {
      PdfPages.register(messenger: reg.messenger())
      PdfWriter.register(messenger: reg.messenger())
    }
    if let reg = engineBridge.pluginRegistry.registrar(forPlugin: "LocalRollFiles") {
      FilePreview.register(messenger: reg.messenger())
      OwnerKey.register(messenger: reg.messenger())
      Notify.register(messenger: reg.messenger())
      SharedIn.register(messenger: reg.messenger())
      PhoneExtras.register(messenger: reg.messenger())
    }
    if let reg = engineBridge.pluginRegistry.registrar(forPlugin: "LocalRollClip") {
      ClipMaker.register(messenger: reg.messenger())
    }
  }
}

/// The window; told when the share sheet's Keepnear opens this one.
class SceneDelegate: FlutterSceneDelegate {
  override func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    SharedIn.opened(connectionOptions.urlContexts.map { $0.url })
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    super.scene(scene, openURLContexts: URLContexts)
    SharedIn.opened(URLContexts.map { $0.url })
  }
}

/// What the share sheet's Keepnear hands over (beta.243; see
/// ios/ShareExtension and lib/services/shared_in.dart): fetched from it over
/// a connection inside the phone, with the key that came in the address; if
/// that fails, from a pasteboard of our own (small things).
/// Channel: localroll/shared.
enum SharedIn {
  private static var channel: FlutterMethodChannel?
  private static var from: (port: UInt16, key: String)?

  /// The list taken last and, from the pasteboard, all the files' bytes.
  private static var files: [[String: Any]] = []
  private static var board: Data?
  private static let queue = DispatchQueue(label: "keepnear.shared")

  static func opened(_ urls: [URL]) {
    for u in urls where u.scheme == "keepnear-share" {
      let q = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
      let port = UInt16(q.first { $0.name == "port" }?.value ?? "") ?? 0
      from = (port, q.first { $0.name == "key" }?.value ?? "")
      channel?.invokeMethod("shared", arguments: nil)
    }
  }

  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/shared", binaryMessenger: messenger)
    channel = ch
    ch.setMethodCallHandler { call, result in
      switch call.method {
      case "take": take { r in DispatchQueue.main.async { result(r) } }
      case "copy": copy { r in DispatchQueue.main.async { result(r) } }
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func take(_ done: @escaping ([String: Any]?) -> Void) {
    let f = from
    files = []
    board = nil
    func list(_ d: Data?) -> [String: Any]? {
      guard let d, let m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return nil }
      files = m["files"] as? [[String: Any]] ?? []
      var out: [String: Any] = ["ids": files.map { _ in "" }]
      if let t = m["text"] as? String { out["text"] = t }
      return out
    }
    func waiting() -> [String: Any]? {
      guard let b = UIPasteboard(name: UIPasteboard.Name("io.github.lixuedenon.localroll.shared"), create: false),
            let d = b.data(forPasteboardType: "public.data"), d.count > 4 else { return nil }
      b.items = []
      let n = d.prefix(4).reduce(0) { $0 << 8 | Int($1) }
      guard n > 0, d.count >= 4 + n, let m = list(d.subdata(in: 4..<(4 + n))) else { return nil }
      board = d.subdata(in: (4 + n)..<d.count)
      return m
    }
    guard let f, f.port > 0 else {
      from = nil
      return done(waiting())
    }
    let c = SharedAsker(f.port, f.key, "list", into: nil)
    c.go(queue) { d in
      DispatchQueue.main.async {
        if let m = list(d) {
          // Nothing left behind on the pasteboard.
          UIPasteboard(name: UIPasteboard.Name("io.github.lixuedenon.localroll.shared"), create: false)?.items = []
          if files.isEmpty { finished() }
          return done(m)
        }
        from = nil
        done(waiting())
      }
    }
  }

  private static func finished() {
    if let f = from, f.port > 0 { SharedAsker(f.port, f.key, "done", into: nil).go(queue) { _ in } }
    from = nil
  }

  /// All of them into our temporary folder; missing ones are left out.
  private static func copy(_ done: @escaping ([String]) -> Void) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shared-\(UUID().uuidString)")
    var out: [String] = []
    var at = 0
    func place(_ i: Int) -> URL? {
      // Each in its own folder: two may have the same name.
      let d = dir.appendingPathComponent("\(i)")
      guard (try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)) != nil else { return nil }
      let name = ((files[i]["n"] as? String ?? "file") as NSString).lastPathComponent
      return d.appendingPathComponent(name.isEmpty || name.hasPrefix(".") ? "file" : name)
    }
    func keep(_ i: Int, _ to: URL) {
      let want = (files[i]["s"] as? NSNumber)?.int64Value ?? -1
      let has = ((try? FileManager.default.attributesOfItem(atPath: to.path))?[.size] as? NSNumber)?.int64Value ?? -2
      guard want == has else {
        try? FileManager.default.removeItem(at: to)
        return
      }
      if let m = files[i]["m"] as? Double {
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: m)], ofItemAtPath: to.path)
      }
      out.append(to.path)
    }
    func next(_ i: Int) {
      guard i < files.count else {
        finished()
        files = []
        board = nil
        return done(out)
      }
      guard let to = place(i) else { return next(i + 1) }
      if let b = board {
        let n = (files[i]["s"] as? NSNumber)?.intValue ?? 0
        if n >= 0, at + n <= b.count {
          try? b.subdata(in: at..<(at + n)).write(to: to)
          keep(i, to)
        }
        at += n
        return next(i + 1)
      }
      guard let f = from else { return done(out) }
      SharedAsker(f.port, f.key, "\(i)", into: to).go(queue) { _ in
        DispatchQueue.main.async {
          keep(i, to)
          next(i + 1)
        }
      }
    }
    next(0)
  }
}

// <asker> (also tried on its own by CI, with the other side)
/// One question to the share sheet's part, the answer in memory or a file.
final class SharedAsker {
  private let c: NWConnection
  private let ask: String
  private let into: URL?
  private var got = Data()
  private var file: FileHandle?
  private var done: ((Data?) -> Void)?

  init(_ port: UInt16, _ key: String, _ what: String, into: URL?) {
    c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? 1, using: .tcp)
    ask = "\(key) \(what)\n"
    self.into = into
  }

  func go(_ q: DispatchQueue, _ done: @escaping (Data?) -> Void) {
    self.done = done
    if let into {
      FileManager.default.createFile(atPath: into.path, contents: nil)
      file = try? FileHandle(forWritingTo: into)
    }
    var ready = false
    c.stateUpdateHandler = { [self] s in
      switch s {
      case .ready:
        ready = true
        more()
      case .waiting, .failed: end(nil) // nobody there
      default: break
      }
    }
    c.start(queue: q)
    c.send(content: Data(ask.utf8), completion: .contentProcessed { _ in })
    q.asyncAfter(deadline: .now() + 6) { [self] in if !ready { end(nil) } }
  }

  private func more() {
    c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] d, _, over, e in
      if let d {
        if let file { file.write(d) } else { got.append(d) }
      }
      if e != nil { return end(nil) }
      if over { return end(got) }
      more()
    }
  }

  private func end(_ d: Data?) {
    guard let f = done else { return }
    done = nil
    file?.closeFile()
    c.stateUpdateHandler = nil
    c.cancel()
    f(d)
  }
}
// </asker>

/// Notifications made on this phone (see lib/services/reminders.dart):
/// shown at once, or "not backed up for 7 days" at a set time — also when
/// the app is closed. Channel: localroll/notify.
enum Notify {
  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/notify", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      let center = UNUserNotificationCenter.current()
      let content = UNMutableNotificationContent()
      content.title = args["title"] as? String ?? ""
      content.body = args["body"] as? String ?? ""
      content.sound = .default
      switch call.method {
      case "ask":
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
          DispatchQueue.main.async { result(ok) }
        }
      case "allowed":
        center.getNotificationSettings { s in
          let ok = s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
          DispatchQueue.main.async { result(ok) }
        }
      case "show":
        let id = args["id"] as? String ?? "note"
        center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { _ in
          DispatchQueue.main.async { result(nil) }
        }
      case "plan":
        // The same name replaces the one set before.
        let at = (args["at"] as? NSNumber)?.doubleValue ?? 0
        let left = at / 1000 - Date().timeIntervalSince1970
        guard left > 1 else {
          result(nil)
          return
        }
        let when = UNTimeIntervalNotificationTrigger(timeInterval: left, repeats: false)
        center.add(UNNotificationRequest(identifier: "remind", content: content, trigger: when)) { _ in
          DispatchQueue.main.async { result(nil) }
        }
      case "unplan":
        center.removePendingNotificationRequests(withIdentifiers: ["remind"])
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// Free space and original sizes, so a nearly full iPhone can still back up
/// everything: photo_manager exports each original to a temporary copy, and
/// that copy needs room.
enum StorageInfo {
  /// Bytes available for "important" writes (what iOS really lets us use).
  static func freeBytes() -> Int64 {
    let url = URL(fileURLWithPath: NSTemporaryDirectory())
    if let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
       let cap = v.volumeAvailableCapacityForImportantUsage {
      return cap
    }
    return -1
  }

  /// Original size of each asset (photo or video, plus a Live Photo's
  /// video) — for the backup preview and the size filters.
  static func originalSizes(ids: [String]) -> [String: Int64] {
    var out: [String: Int64] = [:]
    let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
    let main: Set<PHAssetResourceType> = [.photo, .video, .fullSizePhoto, .fullSizeVideo]
    let paired: Set<PHAssetResourceType> = [.pairedVideo, .fullSizePairedVideo]
    assets.enumerateObjects { asset, _, _ in
      var a: Int64 = 0
      var b: Int64 = 0
      for r in PHAssetResource.assetResources(for: asset) {
        guard let n = r.value(forKey: "fileSize") as? Int64 else { continue }
        if main.contains(r.type) { a = max(a, n) } else if paired.contains(r.type) { b = max(b, n) }
      }
      out[asset.localIdentifier] = a + b
    }
    return out
  }

  /// Size of the original (or, with [live], of the Live Photo's video);
  /// -1 if unknown. Includes originals that are only in iCloud.
  static func originalSize(id: String, live: Bool) -> Int64 {
    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return -1 }
    let wanted: Set<PHAssetResourceType> = live
      ? [.pairedVideo, .fullSizePairedVideo]
      : [.photo, .video, .fullSizePhoto, .fullSizeVideo]
    var best: Int64 = -1
    for r in PHAssetResource.assetResources(for: asset) where wanted.contains(r.type) {
      if let n = r.value(forKey: "fileSize") as? Int64, n > best { best = n }
    }
    return best
  }
}

/// Keeps uploads running when the app leaves the foreground.
/// iOS 26+: a user-initiated BGContinuedProcessingTask (system progress UI,
/// no time limit while progress is reported). Older iOS: the usual ~30 s
/// grace period only. Channel: localroll/background.
enum BackgroundTransfer {
  static var channel: FlutterMethodChannel?
  static var shortTask: UIBackgroundTaskIdentifier = .invalid

  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/background", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      let title = args["title"] as? String ?? "LocalRoll"
      let text = args["text"] as? String ?? ""
      switch call.method {
      case "start":
        beginShortTask()
        var mode = "short"
        if #available(iOS 26.0, *) {
          if ContinuedTransfer.submit(title: title, text: text) { mode = "continued" }
        }
        result(mode)
      case "update":
        if #available(iOS 26.0, *) {
          ContinuedTransfer.update(title: title, text: text, fraction: args["progress"] as? Double ?? -1)
        }
        result(nil)
      case "stop":
        if #available(iOS 26.0, *) {
          ContinuedTransfer.finish(success: args["success"] as? Bool ?? true)
        }
        endShortTask()
        result(nil)
      case "graceBegin":
        // A few seconds after leaving the app, to tell the PCs "I'm leaving".
        endGraceTask()
        graceTask = UIApplication.shared.beginBackgroundTask(withName: "LocalRoll goodbye") {
          endGraceTask()
        }
        result(nil)
      case "graceEnd":
        endGraceTask()
        result(nil)
      case "freeSpace":
        result(StorageInfo.freeBytes())
      case "assetSize":
        result(StorageInfo.originalSize(id: args["id"] as? String ?? "", live: args["live"] as? Bool ?? false))
      case "assetSizes":
        // Whole batches off the main thread: a library has tens of thousands.
        let ids = args["ids"] as? [String] ?? []
        DispatchQueue.global(qos: .userInitiated).async {
          let sizes = StorageInfo.originalSizes(ids: ids)
          DispatchQueue.main.async { result(sizes) }
        }
      case "battery":
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = UIDevice.current.batteryLevel
        let state = UIDevice.current.batteryState
        result([
          "level": level < 0 ? -1 : Int(level * 100),
          "charging": state == .charging || state == .full,
        ])
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }

  static func expired() {
    DispatchQueue.main.async { channel?.invokeMethod("expired", arguments: nil) }
  }

  private static func beginShortTask() {
    endShortTask()
    shortTask = UIApplication.shared.beginBackgroundTask(withName: "LocalRoll transfer") {
      endShortTask()
    }
  }

  static var graceTask: UIBackgroundTaskIdentifier = .invalid

  private static func endGraceTask() {
    if graceTask != .invalid {
      UIApplication.shared.endBackgroundTask(graceTask)
      graceTask = .invalid
    }
  }

  private static func endShortTask() {
    if shortTask != .invalid {
      UIApplication.shared.endBackgroundTask(shortTask)
      shortTask = .invalid
    }
  }
}

@available(iOS 26.0, *)
enum ContinuedTransfer {
  static var identifier: String { (Bundle.main.bundleIdentifier ?? "localroll") + ".transfer" }
  static var registered = false
  static var task: BGContinuedProcessingTask?
  /// Set when Flutter already finished before iOS handed us the task.
  static var finished = false
  static var lastTitle = "LocalRoll"

  static func registerIfPermitted() {
    // Registering an identifier missing from Info.plist crashes; a re-signed
    // build with a changed bundle id simply falls back to the short task.
    let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
    guard permitted.contains(identifier) else { return }
    registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { t in
      guard let t = t as? BGContinuedProcessingTask else {
        t.setTaskCompleted(success: false)
        return
      }
      if finished {
        t.setTaskCompleted(success: true)
        return
      }
      t.progress.totalUnitCount = 1000
      t.expirationHandler = {
        task = nil
        BackgroundTransfer.expired()
      }
      task = t
    }
  }

  static func submit(title: String, text: String) -> Bool {
    guard registered else { return false }
    finished = false
    lastTitle = title
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: text)
    do {
      try BGTaskScheduler.shared.submit(request)
      return true
    } catch {
      return false
    }
  }

  static func update(title: String, text: String, fraction: Double) {
    guard let t = task else { return }
    if fraction >= 0 {
      t.progress.completedUnitCount = Int64(min(max(fraction, 0), 1) * 1000)
    }
    lastTitle = title
    t.updateTitle(title, subtitle: text)
  }

  static func finish(success: Bool) {
    finished = true
    if let t = task {
      t.progress.completedUnitCount = t.progress.totalUnitCount
      t.setTaskCompleted(success: success)
    }
    task = nil
    BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
  }
}

/// Calls Apple's permission APIs directly (no plugins) so we can tell an app
/// problem from a system one. Channel: localroll/diag.
enum PermissionDiag {
  static var channel: FlutterMethodChannel?

  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/diag", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      switch call.method {
      case "info":
        result(info())
      case "photos":
        let t = Date()
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
          let ms = Int(Date().timeIntervalSince(t) * 1000)
          DispatchQueue.main.async { result("photos=\(status.rawValue) \(ms)ms") }
        }
      case "camera":
        let t = Date()
        AVCaptureDevice.requestAccess(for: .video) { ok in
          let ms = Int(Date().timeIntervalSince(t) * 1000)
          DispatchQueue.main.async { result("camera=\(ok) \(ms)ms") }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    channel = ch
  }

  static func info() -> String {
    let app = UIApplication.shared
    let states = ["active", "inactive", "background"]
    let appState = app.applicationState.rawValue < states.count ? states[app.applicationState.rawValue] : "?"
    let scenes = app.connectedScenes.map { s -> String in
      let names = [-1: "unattached", 0: "fgActive", 1: "fgInactive", 2: "background"]
      return names[s.activationState.rawValue] ?? "\(s.activationState.rawValue)"
    }.joined(separator: ",")
    let keyWindow = app.connectedScenes.compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }.contains { $0.isKeyWindow }
    let profile = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil
    return [
      "iOS \(UIDevice.current.systemVersion)",
      "bundle=\(Bundle.main.bundleIdentifier ?? "?")",
      "app=\(appState) scenes=[\(scenes)] keyWindow=\(keyWindow)",
      "photosStatus=\(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)",
      "cameraStatus=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)",
      "profile=\(profile)",
    ].joined(separator: "\n")
  }
}

/// PDF pages as pictures with PDFKit (see lib/services/pdf_pages.dart).
/// Channel: localroll/pdf.
enum PdfPages {
  static let queue = DispatchQueue(label: "localroll.pdf", qos: .userInitiated)

  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/pdf", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      guard let path = args["path"] as? String else {
        result(FlutterError(code: "arg", message: "path missing", details: nil))
        return
      }
      queue.async {
        let doc = PDFDocument(url: URL(fileURLWithPath: path))
        var out: Any? = nil
        var known = true
        switch call.method {
        case "count":
          out = doc?.pageCount ?? 0
        case "render":
          let index = args["page"] as? Int ?? 0
          let width = CGFloat(min(max(args["width"] as? Int ?? 1080, 64), 2400))
          if let doc = doc, doc.pageCount > 0, let page = doc.page(at: min(max(index, 0), doc.pageCount - 1)) {
            out = render(page, width: width).map { FlutterStandardTypedData(bytes: $0) }
          }
        default:
          known = false
        }
        DispatchQueue.main.async {
          if !known {
            result(FlutterMethodNotImplemented)
          } else if let out = out {
            result(out)
          } else {
            result(FlutterError(code: "pdf", message: "can't read", details: nil))
          }
        }
      }
    }
  }

  /// One page as a JPEG [width] pixels wide, upright, on white paper.
  static func render(_ page: PDFPage, width: CGFloat) -> Data? {
    let box = page.bounds(for: .mediaBox)
    let turned = abs(page.rotation) % 180 == 90
    let pw = turned ? box.height : box.width
    let ph = turned ? box.width : box.height
    guard pw > 0, ph > 0 else { return nil }
    let size = CGSize(width: width, height: min(max(1, (width * ph / pw).rounded()), 6000))
    let thumb = page.thumbnail(of: size, for: .mediaBox)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
      UIColor.white.setFill()
      ctx.fill(CGRect(origin: .zero, size: size))
      thumb.draw(in: CGRect(origin: .zero, size: size))
    }
    return image.jpegData(compressionQuality: 0.88)
  }
}

/// Writes a new PDF from pages of others with PDFKit: each page drawn as it
/// is (its text stays text, its notes drawn in), turned, with a see-through
/// picture of what was drawn / placed on it (see lib/services/pdf_writer.dart).
/// Page by page into the file. Channel: localroll/pdfedit.
enum PdfWriter {
  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/pdfedit", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "write":
        guard let pages = args["pages"] as? [[String: Any]], let out = args["out"] as? String else {
          result(FlutterError(code: "arg", message: "pages / out missing", details: nil))
          return
        }
        PdfPages.queue.async {
          let ok = write(pages, to: out)
          DispatchQueue.main.async { result(ok) }
        }
      case "fields":
        guard let path = args["path"] as? String else {
          result(FlutterError(code: "arg", message: "path missing", details: nil))
          return
        }
        PdfPages.queue.async {
          let list = fields(path)
          DispatchQueue.main.async { result(list) }
        }
      case "fill":
        guard let path = args["path"] as? String, let values = args["values"] as? [[String: Any]], let out = args["out"] as? String else {
          result(FlutterError(code: "arg", message: "path / values / out missing", details: nil))
          return
        }
        PdfPages.queue.async {
          let ok = fill(path, values, to: out)
          DispatchQueue.main.async { result(ok) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// The form's fields that can be filled in (see PdfFormField).
  static func fields(_ path: String) -> [[String: Any]] {
    guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { return [] }
    var out: [[String: Any]] = []
    for pi in 0..<doc.pageCount {
      guard let page = doc.page(at: pi) else { continue }
      for a in page.annotations where a.type == "Widget" && !a.isReadOnly {
        var kind: String? = nil
        switch a.widgetFieldType {
        case .text: kind = "text"
        case .choice: kind = "choice"
        case .button:
          if a.widgetControlType == .checkBoxControl { kind = "check" }
          else if a.widgetControlType == .radioButtonControl { kind = "radio" }
        default: kind = nil
        }
        guard let k = kind else { continue }
        let choices = a.choices ?? []
        let value = a.widgetStringValue ?? ""
        let b = a.bounds
        out.append([
          "page": pi,
          "kind": k,
          "name": a.fieldName ?? "",
          "label": (a.value(forAnnotationKey: PDFAnnotationKey(rawValue: "/TU")) as? String) ?? "",
          "value": value,
          "checked": a.buttonWidgetState == .onState,
          "options": choices,
          "selected": choices.firstIndex(of: value) ?? -1,
          "multiline": a.isMultiline,
          "l": Double(b.minX), "b": Double(b.minY), "r": Double(b.maxX), "t": Double(b.maxY),
        ])
      }
    }
    return out
  }

  /// The fields set; the PDF written to [out] (still a form).
  static func fill(_ path: String, _ values: [[String: Any]], to out: String) -> Bool {
    guard let doc = PDFDocument(url: URL(fileURLWithPath: path)) else { return false }
    for v in values {
      guard let pi = v["page"] as? Int, pi >= 0, pi < doc.pageCount, let page = doc.page(at: pi) else { continue }
      let l = v["l"] as? Double ?? 0, b = v["b"] as? Double ?? 0, r = v["r"] as? Double ?? 0, t = v["t"] as? Double ?? 0
      guard let a = page.annotations.first(where: {
        $0.type == "Widget" && abs(Double($0.bounds.minX) - l) < 0.6 && abs(Double($0.bounds.minY) - b) < 0.6 &&
          abs(Double($0.bounds.maxX) - r) < 0.6 && abs(Double($0.bounds.maxY) - t) < 0.6
      }) else { continue }
      switch v["kind"] as? String {
      case "text":
        a.widgetStringValue = v["value"] as? String ?? ""
      case "check":
        let on = (v["value"] as? Int ?? 0) == 1
        if on, a.widgetControlType == .radioButtonControl, let name = a.fieldName {
          // The others of its group off.
          for p2 in 0..<doc.pageCount {
            for o in doc.page(at: p2)?.annotations ?? [] where o !== a && o.fieldName == name && o.widgetControlType == .radioButtonControl {
              o.buttonWidgetState = .offState
            }
          }
        }
        a.buttonWidgetState = on ? .onState : .offState
      case "pick":
        let i = v["value"] as? Int ?? -1
        if let c = a.choices, i >= 0, i < c.count { a.widgetStringValue = c[i] }
      default:
        break
      }
    }
    let tmp = out + ".part"
    guard doc.write(to: URL(fileURLWithPath: tmp)) else { return false }
    try? FileManager.default.removeItem(atPath: out)
    do {
      try FileManager.default.moveItem(atPath: tmp, toPath: out)
      return true
    } catch {
      return false
    }
  }

  static func write(_ pages: [[String: Any]], to out: String) -> Bool {
    var docs: [String: PDFDocument] = [:]
    struct One { let page: PDFPage; let size: CGSize; let stamp: String?; let turn: Int }
    var list: [One] = []
    for p in pages {
      guard let src = p["src"] as? String, let index = p["index"] as? Int else { continue }
      if docs[src] == nil { docs[src] = PDFDocument(url: URL(fileURLWithPath: src)) }
      guard let doc = docs[src], index >= 0, index < doc.pageCount,
            let original = doc.page(at: index), let page = original.copy() as? PDFPage else { continue }
      let turn = (p["turn"] as? Int ?? 0) % 4
      page.rotation = (page.rotation + turn * 90) % 360
      let box = page.bounds(for: .cropBox)
      let turned = abs(page.rotation) % 180 == 90
      let size = turned ? CGSize(width: box.height, height: box.width) : box.size
      list.append(One(page: page, size: size, stamp: p["png"] as? String, turn: turn))
    }
    guard !list.isEmpty else { return false }
    let tmp = URL(fileURLWithPath: out + ".part")
    let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: list[0].size))
    do {
      try renderer.writePDF(to: tmp) { ctx in
        for one in list {
          let rect = CGRect(origin: .zero, size: one.size)
          ctx.beginPage(withBounds: rect, pageInfo: [:])
          let cg = ctx.cgContext
          cg.saveGState()
          // PDFKit draws in the PDF's own space (y up), turned as the page is.
          cg.translateBy(x: 0, y: one.size.height)
          cg.scaleBy(x: 1, y: -1)
          one.page.transform(cg, for: .cropBox)
          one.page.draw(with: .cropBox, to: cg)
          cg.restoreGState()
          // What was drawn / placed: it covers the page as it was shown
          // before the turn, so it turns with the page.
          if let s = one.stamp, let img = UIImage(contentsOfFile: s) {
            let before = one.turn % 2 == 1 ? CGSize(width: one.size.height, height: one.size.width) : one.size
            cg.saveGState()
            cg.translateBy(x: one.size.width / 2, y: one.size.height / 2)
            cg.rotate(by: CGFloat(one.turn) * .pi / 2)
            img.draw(in: CGRect(x: -before.width / 2, y: -before.height / 2, width: before.width, height: before.height))
            cg.restoreGState()
          }
        }
      }
      let dest = URL(fileURLWithPath: out)
      try? FileManager.default.removeItem(at: dest)
      try FileManager.default.moveItem(at: tmp, to: dest)
      return true
    } catch {
      try? FileManager.default.removeItem(at: tmp)
      return false
    }
  }
}

/// The system preview (Quick Look) inside LocalRoll: Word, Excel,
/// PowerPoint, Pages, Numbers, Keynote, text, CSV, RTF, web pages, audio…
/// and opening a web address. Channel: localroll/files.
final class FilePreview: NSObject, QLPreviewControllerDataSource {
  static let shared = FilePreview()
  private var url: URL?

  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/files", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "deviceName":
        // The phone's own name (iOS 16+ gives just "iPhone" without a
        // special entitlement — that is fine, it is used as it comes).
        result(UIDevice.current.name)
      case "preview":
        result(shared.show(path: args["path"] as? String ?? ""))
      case "ocr":
        // The words in a photo, read on this phone (Vision); beta.240.
        let path = args["path"] as? String ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
          guard let img = UIImage(contentsOfFile: path), let cg = img.cgImage else {
            DispatchQueue.main.async { result(FlutterError(code: "ocr", message: "not a picture", details: nil)) }
            return
          }
          let turned: [UIImage.Orientation: CGImagePropertyOrientation] = [
            .up: .up, .down: .down, .left: .left, .right: .right,
            .upMirrored: .upMirrored, .downMirrored: .downMirrored, .leftMirrored: .leftMirrored, .rightMirrored: .rightMirrored,
          ]
          let req = VNRecognizeTextRequest()
          req.recognitionLevel = .accurate
          req.usesLanguageCorrection = true
          if #available(iOS 16.0, *) { req.automaticallyDetectsLanguage = true }
          // The phone's own languages first, then the usual ones.
          let can = (try? req.supportedRecognitionLanguages()) ?? []
          var langs: [String] = []
          for l in Locale.preferredLanguages + ["zh-Hans", "en-US", "zh-Hant", "ja-JP", "ko-KR"] {
            if let m = can.first(where: { $0 == l || l.hasPrefix($0) || $0.hasPrefix(String(l.prefix(2)) + "-") && !l.hasPrefix("zh") }), !langs.contains(m) {
              langs.append(m)
            }
          }
          if !langs.isEmpty { req.recognitionLanguages = langs }
          do {
            try VNImageRequestHandler(cgImage: cg, orientation: turned[img.imageOrientation] ?? .up).perform([req])
            let text = (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
            DispatchQueue.main.async { result(text) }
          } catch {
            DispatchQueue.main.async { result(FlutterError(code: "ocr", message: "\(error)", details: nil)) }
          }
        }
      case "clipboardImage":
        // A copied picture as JPEG (iOS may ask the person to allow pasting).
        if UIPasteboard.general.hasImages, let img = UIPasteboard.general.image, let data = img.jpegData(compressionQuality: 0.92) {
          result(FlutterStandardTypedData(bytes: data))
        } else {
          result(nil)
        }
      case "toJpeg":
        // Any photo (HEIC too) as an upright JPEG, at most maxSide pixels.
        let path = args["path"] as? String ?? ""
        let maxSide = (args["maxSide"] as? NSNumber)?.doubleValue ?? 0
        let quality = (args["quality"] as? NSNumber)?.doubleValue ?? 92
        DispatchQueue.global(qos: .userInitiated).async {
          var data: Data? = nil
          if let img = UIImage(contentsOfFile: path) {
            var size = img.size
            let long = max(size.width, size.height)
            if maxSide > 0 && long > CGFloat(maxSide) {
              let k = CGFloat(maxSide) / long
              size = CGSize(width: floor(size.width * k), height: floor(size.height * k))
            }
            let fmt = UIGraphicsImageRendererFormat.default()
            fmt.scale = 1
            let upright = UIGraphicsImageRenderer(size: size, format: fmt).image { _ in
              img.draw(in: CGRect(origin: .zero, size: size))
            }
            data = upright.jpegData(compressionQuality: CGFloat(quality / 100))
          }
          DispatchQueue.main.async {
            result(data.map { FlutterStandardTypedData(bytes: $0) })
          }
        }
      case "openGallery":
        // The Photos app.
        guard let u = URL(string: "photos-redirect://") else {
          result(false)
          return
        }
        UIApplication.shared.open(u, options: [:]) { ok in result(ok) }
      case "openUrl":
        guard let s = args["url"] as? String, s.hasPrefix("https://"), let u = URL(string: s) else {
          result(false)
          return
        }
        UIApplication.shared.open(u, options: [:]) { ok in result(ok) }
      case "thumb":
        // The system's own picture of a file's first page (Word, Excel,
        // PowerPoint, Pages, Numbers, Keynote, text, RTF, video…); nil if
        // it has none (then the app draws one itself).
        let path = args["path"] as? String ?? ""
        let side = CGFloat(args["size"] as? Double ?? 240)
        guard !path.isEmpty else {
          result(nil)
          return
        }
        let req = QLThumbnailGenerator.Request(
          fileAt: URL(fileURLWithPath: path),
          size: CGSize(width: side, height: side),
          scale: 1,
          representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: req) { rep, _ in
          let png = rep?.uiImage.pngData()
          DispatchQueue.main.async { result(png.map { FlutterStandardTypedData(bytes: $0) }) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  func show(path: String) -> Bool {
    guard !path.isEmpty else { return false }
    let u = URL(fileURLWithPath: path)
    guard QLPreviewController.canPreview(u as NSURL), let top = FilePreview.topController() else { return false }
    url = u
    let q = QLPreviewController()
    q.dataSource = self
    top.present(q, animated: true)
    return true
  }

  func numberOfPreviewItems(in controller: QLPreviewController) -> Int { url == nil ? 0 : 1 }

  func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
    (url ?? URL(fileURLWithPath: "/")) as NSURL
  }

  static func topController() -> UIViewController? {
    let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
    var top = (windows.first { $0.isKeyWindow } ?? windows.first)?.rootViewController
    while let p = top?.presentedViewController { top = p }
    return top
  }
}

/// A part of a video with still pictures (the drawings) laid over it for
/// stretches of time, made with AVFoundation (see
/// lib/services/clip_maker.dart). Channel: localroll/clip.
enum ClipMaker {
  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/clip", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      guard call.method == "make",
            let a = call.arguments as? [String: Any],
            let input = a["input"] as? String,
            let output = a["output"] as? String else {
        result(FlutterMethodNotImplemented)
        return
      }
      let startMs = (a["startMs"] as? NSNumber)?.int64Value ?? 0
      let endMs = (a["endMs"] as? NSNumber)?.int64Value ?? 0
      let overlays = a["overlays"] as? [[String: Any]] ?? []
      let maxSide = (a["maxSide"] as? NSNumber)?.doubleValue ?? 0
      make(input: input, output: output, startMs: startMs, endMs: endMs, overlays: overlays, maxSide: maxSide) { err in
        DispatchQueue.main.async {
          if let err = err {
            result(FlutterError(code: "clip", message: err, details: nil))
          } else {
            result(true)
          }
        }
      }
    }
  }

  static func make(input: String, output: String, startMs: Int64, endMs: Int64,
                   overlays: [[String: Any]], maxSide: Double = 0, done: @escaping (String?) -> Void) {
    let asset = AVURLAsset(url: URL(fileURLWithPath: input))
    guard let vTrack = asset.tracks(withMediaType: .video).first else {
      done("no video track")
      return
    }
    let total = asset.duration
    let start = CMTime(value: CMTimeValue(startMs), timescale: 1000)
    var end = CMTime(value: CMTimeValue(endMs), timescale: 1000)
    if CMTimeCompare(end, total) > 0 { end = total }
    let range = CMTimeRange(start: start, end: end)
    let comp = AVMutableComposition()
    guard let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
      done("no composition track")
      return
    }
    do {
      try cv.insertTimeRange(range, of: vTrack, at: .zero)
      if let aTrack = asset.tracks(withMediaType: .audio).first,
         let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
        try ca.insertTimeRange(range, of: aTrack, at: .zero)
      }
    } catch {
      done(error.localizedDescription)
      return
    }
    // Upright, as it is shown.
    let t = vTrack.preferredTransform
    let box = CGRect(origin: .zero, size: vTrack.naturalSize).applying(t)
    var size = CGSize(width: abs(box.width), height: abs(box.height))
    var upright = t.concatenating(CGAffineTransform(translationX: -box.origin.x, y: -box.origin.y))
    // Smaller ("compress"): the longer side at most maxSide.
    let long = max(size.width, size.height)
    if maxSide > 0 && long > CGFloat(maxSide) {
      let k = CGFloat(maxSide) / long
      upright = upright.concatenating(CGAffineTransform(scaleX: k, y: k))
      size = CGSize(width: floor(size.width * k / 2) * 2, height: floor(size.height * k / 2) * 2)
    }

    let instr = AVMutableVideoCompositionInstruction()
    instr.timeRange = CMTimeRange(start: .zero, duration: range.duration)
    let li = AVMutableVideoCompositionLayerInstruction(assetTrack: cv)
    li.setTransform(upright, at: .zero)
    instr.layerInstructions = [li]
    let vc = AVMutableVideoComposition()
    vc.instructions = [instr]
    vc.renderSize = size
    let fps = vTrack.nominalFrameRate > 0 ? Int32(min(max(vTrack.nominalFrameRate.rounded(), 1), 60)) : 30
    vc.frameDuration = CMTime(value: 1, timescale: fps)

    // The drawings: each picture shown only for its stretch.
    let frame = CGRect(origin: .zero, size: size)
    let parent = CALayer()
    parent.frame = frame
    parent.isGeometryFlipped = true
    let video = CALayer()
    video.frame = frame
    parent.addSublayer(video)
    let dur = max(CMTimeGetSeconds(range.duration), 0.001)
    for o in overlays {
      guard let p = o["path"] as? String, let img = UIImage(contentsOfFile: p)?.cgImage else { continue }
      let s = ((o["startMs"] as? NSNumber)?.doubleValue ?? 0) / 1000
      let e = ((o["endMs"] as? NSNumber)?.doubleValue ?? 0) / 1000
      let l = CALayer()
      l.frame = frame
      l.contents = img
      l.contentsGravity = .resize
      l.opacity = 0
      let an = CAKeyframeAnimation(keyPath: "opacity")
      an.calculationMode = .discrete
      an.values = [0, 1, 0]
      an.keyTimes = [0, NSNumber(value: min(max(s / dur, 0), 1)), NSNumber(value: min(max(e / dur, 0), 1)), 1]
      an.beginTime = AVCoreAnimationBeginTimeAtZero
      an.duration = dur
      an.isRemovedOnCompletion = false
      an.fillMode = .both
      l.add(an, forKey: "shown")
      parent.addSublayer(l)
    }
    vc.animationTool = AVVideoCompositionCoreAnimationTool(postProcessingAsVideoLayer: video, in: parent)

    let url = URL(fileURLWithPath: output)
    try? FileManager.default.removeItem(at: url)
    guard let ex = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetHighestQuality) else {
      done("no export session")
      return
    }
    ex.outputURL = url
    ex.outputFileType = .mp4
    ex.videoComposition = vc
    ex.shouldOptimizeForNetworkUse = true
    ex.exportAsynchronously {
      if ex.status == .completed {
        done(nil)
      } else {
        done(ex.error?.localizedDescription ?? "export status \(ex.status.rawValue)")
      }
    }
  }
}

/// The key in the Secure Enclave that signs only after the phone's owner
/// confirmed (Face ID, Touch ID or the code): what a PC reached from outside
/// asks for (beta.225). Kept as the chip's own sealed blob, useless on any
/// other device. Channel: localroll/owner.
enum OwnerKey {
  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/owner", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "public":
        DispatchQueue.global(qos: .userInitiated).async {
          let der = try? load(context: nil).publicKey.derRepresentation.base64EncodedString()
          DispatchQueue.main.async { result(der) }
        }
      case "sign":
        guard let data = (args["data"] as? FlutterStandardTypedData)?.data else { return result(nil) }
        let ctx = LAContext()
        ctx.localizedReason = args["reason"] as? String ?? "Keepnear"
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
          return result(FlutterError(code: "no_lock", message: nil, details: nil))
        }
        DispatchQueue.global(qos: .userInitiated).async {
          let out: Any
          do {
            out = try load(context: ctx).signature(for: data).derRepresentation.base64EncodedString()
          } catch {
            out = FlutterError(code: "refused", message: "\(error)", details: nil)
          }
          DispatchQueue.main.async { result(out) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func file() throws -> URL {
    let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    return dir.appendingPathComponent("owner.key")
  }

  /// The key; made anew when there is none (needs a code set on the phone).
  private static func load(context: LAContext?) throws -> SecureEnclave.P256.Signing.PrivateKey {
    let f = try file()
    if let blob = try? Data(contentsOf: f),
      let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: context) {
      return key
    }
    var error: Unmanaged<CFError>?
    guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, [.privateKeyUsage, .userPresence], &error) else {
      throw error!.takeRetainedValue() as Error
    }
    let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access, authenticationContext: context)
    try key.dataRepresentation.write(to: f, options: .atomic)
    return key
  }
}

/// Contacts, calendar, reminders and chosen folders, for moving to another
/// phone and whole backups (beta.252; see lib/services/phone_extras.dart,
/// the entries are described in packages/core phone_pack.dart).
/// Channel: localroll/extras. Lists travel as JSON text.
enum PhoneExtras {
  private static let queue = DispatchQueue(label: "keepnear.extras", qos: .userInitiated)
  private static let events = EKEventStore()
  private static let people = CNContactStore()
  private static var picker: FolderPicker?

  static func register(messenger: FlutterBinaryMessenger) {
    let ch = FlutterMethodChannel(name: "localroll/extras", binaryMessenger: messenger)
    ch.setMethodCallHandler { call, result in
      let a = call.arguments as? [String: Any] ?? [:]
      let what = a["what"] as? String ?? ""
      func back(_ v: Any?) { DispatchQueue.main.async { result(v) } }
      switch call.method {
      case "access":
        access(what, ask: a["ask"] as? Bool ?? false, back)
      case "read":
        queue.async {
          switch what {
          case "contacts": back(json(readContacts()))
          case "calendar": back(json(readEvents()))
          case "reminders": readReminders { back(json($0)) }
          default: back(nil)
          }
        }
      case "add":
        let items = list(a["json"] as? String ?? "")
        let title = a["title"] as? String ?? "Keepnear"
        queue.async {
          switch what {
          case "contacts": back(addContacts(items))
          case "calendar": back(addEvents(items, title))
          case "reminders": back(addReminders(items, title))
          default: back(0)
          }
        }
      case "openSettings":
        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
        back(nil)
      case "folders":
        back(Folders.saved.map { ["id": $0["id"] as? String ?? "", "name": $0["name"] as? String ?? ""] })
      case "pickFolder":
        guard let top = top() else { return back(nil) }
        let p = FolderPicker { url in
          picker = nil
          back(url.flatMap { Folders.add($0) })
        }
        picker = p
        p.show(from: top)
      case "dropFolder":
        Folders.drop(a["id"] as? String ?? "")
        back(nil)
      case "listFolder":
        let id = a["id"] as? String ?? ""
        queue.async { back(json(Folders.list(id))) }
      case "openFile":
        let id = a["id"] as? String ?? "", rel = a["rel"] as? String ?? ""
        queue.async { back(Folders.copy(id, rel)) }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func top() -> UIViewController? {
    let w = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap { $0.windows }
    var v = (w.first { $0.isKeyWindow } ?? w.first)?.rootViewController
    while let p = v?.presentedViewController { v = p }
    return v
  }

  private static func json(_ v: [[String: Any]]?) -> String? {
    guard let v, let d = try? JSONSerialization.data(withJSONObject: v) else { return nil }
    return String(data: d, encoding: .utf8)
  }

  private static func list(_ s: String) -> [[String: Any]] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [[String: Any]] ?? []
  }

  // MARK: may we

  private static func access(_ what: String, ask: Bool, _ done: @escaping (Any?) -> Void) {
    if what == "contacts" {
      let st = CNContactStore.authorizationStatus(for: .contacts)
      if st == .notDetermined {
        if !ask { return done("ask") }
        people.requestAccess(for: .contacts) { ok, _ in done(ok ? "yes" : "no") }
        return
      }
      return done(st == .denied || st == .restricted ? "no" : "yes")
    }
    let type: EKEntityType = what == "reminders" ? .reminder : .event
    let st = EKEventStore.authorizationStatus(for: type)
    if st == .notDetermined {
      if !ask { return done("ask") }
      let got: (Bool, Error?) -> Void = { ok, _ in done(ok ? "yes" : "no") }
      if #available(iOS 17.0, *) {
        if type == .event { events.requestFullAccessToEvents(completion: got) } else { events.requestFullAccessToReminders(completion: got) }
      } else {
        events.requestAccess(to: type, completion: got)
      }
      return
    }
    if #available(iOS 17.0, *) { return done(st == .fullAccess ? "yes" : "no") }
    done(st == .authorized ? "yes" : "no")
  }

  // MARK: contacts

  private static let labels: [(String, String)] = [
    (CNLabelPhoneNumberMobile, "mobile"), (CNLabelPhoneNumberiPhone, "iphone"), (CNLabelPhoneNumberMain, "main"),
    (CNLabelPhoneNumberHomeFax, "home fax"), (CNLabelPhoneNumberWorkFax, "work fax"), (CNLabelPhoneNumberPager, "pager"),
    (CNLabelHome, "home"), (CNLabelWork, "work"), (CNLabelOther, "other"), (CNLabelURLAddressHomePage, "homepage"),
  ]
  private static func plain(_ l: String?) -> String {
    guard let l, !l.isEmpty else { return "other" }
    if let k = labels.first(where: { $0.0 == l }) { return k.1 }
    return l.hasPrefix("_$!<") ? CNLabeledValue<NSString>.localizedString(forLabel: l) : l
  }
  private static func label(_ p: String) -> String { labels.first { $0.1 == p }?.0 ?? p }

  private static func readContacts() -> [[String: Any]]? {
    let keys: [CNKeyDescriptor] = [
      CNContactGivenNameKey, CNContactFamilyNameKey, CNContactMiddleNameKey, CNContactNamePrefixKey, CNContactNameSuffixKey,
      CNContactNicknameKey, CNContactOrganizationNameKey, CNContactDepartmentNameKey, CNContactJobTitleKey,
      CNContactPhoneNumbersKey, CNContactEmailAddressesKey, CNContactPostalAddressesKey, CNContactUrlAddressesKey,
      CNContactBirthdayKey, CNContactThumbnailImageDataKey,
    ].map { $0 as CNKeyDescriptor }
    let rq = CNContactFetchRequest(keysToFetch: keys)
    var out: [[String: Any]] = []
    do {
      try people.enumerateContacts(with: rq) { c, _ in
        var m: [String: Any] = [:]
        func put(_ k: String, _ v: String) { if !v.isEmpty { m[k] = v } }
        put("g", c.givenName); put("f", c.familyName); put("m", c.middleName); put("px", c.namePrefix); put("sx", c.nameSuffix)
        put("nk", c.nickname); put("o", c.organizationName); put("d", c.departmentName); put("t", c.jobTitle)
        if !c.phoneNumbers.isEmpty { m["ph"] = c.phoneNumbers.map { [plain($0.label), $0.value.stringValue] } }
        if !c.emailAddresses.isEmpty { m["em"] = c.emailAddresses.map { [plain($0.label), $0.value as String] } }
        if !c.urlAddresses.isEmpty { m["ur"] = c.urlAddresses.map { [plain($0.label), $0.value as String] } }
        if !c.postalAddresses.isEmpty {
          m["ad"] = c.postalAddresses.map { a -> [String: String] in
            ["l": plain(a.label), "s": a.value.street, "c": a.value.city, "r": a.value.state, "z": a.value.postalCode, "y": a.value.country]
          }
        }
        if let b = c.birthday, let mo = b.month, let da = b.day {
          m["bd"] = (b.year.map { String(format: "%04d", $0) } ?? "-") + String(format: "-%02d-%02d", mo, da)
        }
        if let i = c.thumbnailImageData { m["im"] = i.base64EncodedString() }
        out.append(m)
      }
    } catch { return nil }
    return out
  }

  private static func pairs(_ v: Any?) -> [(String, String)] {
    (v as? [[Any]] ?? []).compactMap { $0.count > 1 ? ("\($0[0])", "\($0[1])") : nil }
  }

  private static func addContacts(_ items: [[String: Any]]) -> Int {
    var n = 0
    func save(_ part: [[String: Any]]) {
      let rq = CNSaveRequest()
      for m in part {
        func s(_ k: String) -> String { m[k] as? String ?? "" }
        let c = CNMutableContact()
        c.givenName = s("g"); c.familyName = s("f"); c.middleName = s("m"); c.namePrefix = s("px"); c.nameSuffix = s("sx")
        c.nickname = s("nk"); c.organizationName = s("o"); c.departmentName = s("d"); c.jobTitle = s("t")
        c.phoneNumbers = pairs(m["ph"]).map { CNLabeledValue(label: label($0.0), value: CNPhoneNumber(stringValue: $0.1)) }
        c.emailAddresses = pairs(m["em"]).map { CNLabeledValue(label: label($0.0), value: $0.1 as NSString) }
        c.urlAddresses = pairs(m["ur"]).map { CNLabeledValue(label: label($0.0), value: $0.1 as NSString) }
        c.postalAddresses = (m["ad"] as? [[String: Any]] ?? []).map { a in
          let p = CNMutablePostalAddress()
          p.street = a["s"] as? String ?? ""; p.city = a["c"] as? String ?? ""; p.state = a["r"] as? String ?? ""
          p.postalCode = a["z"] as? String ?? ""; p.country = a["y"] as? String ?? ""
          return CNLabeledValue(label: label(a["l"] as? String ?? "home"), value: p as CNPostalAddress)
        }
        let bd = s("bd").split(separator: "-").compactMap { Int($0) }
        if bd.count >= 2 {
          var d = DateComponents()
          d.day = bd[bd.count - 1]; d.month = bd[bd.count - 2]
          if bd.count == 3 { d.year = bd[0] }
          c.birthday = d
        }
        if let i = Data(base64Encoded: s("im")), !i.isEmpty { c.imageData = i }
        rq.add(c, toContainerWithIdentifier: nil)
      }
      do {
        try people.execute(rq)
        n += part.count
      } catch {
        // One the phone will not take: the others one by one.
        if part.count > 1 { part.forEach { save([$0]) } }
      }
    }
    var i = 0
    while i < items.count {
      save(Array(items[i..<min(i + 50, items.count)]))
      i += 50
    }
    return n
  }

  // MARK: calendar

  private static let day: DateFormatter = {
    let f = DateFormatter()
    f.calendar = Calendar(identifier: .gregorian)
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f
  }()
  private static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
  private static func date(_ v: Any?) -> Date? { (v as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) } }

  private static func readEvents() -> [[String: Any]]? {
    let cals = events.calendars(for: .event).filter { $0.allowsContentModifications && $0.type != .subscription && $0.type != .birthday }
    if cals.isEmpty { return [] }
    var seen = Set<String>()
    var out: [[String: Any]] = []
    let cal = Calendar(identifier: .gregorian)
    let now = Date()
    // (One question may cover four years at most.)
    for y in stride(from: -20, to: 8, by: 4) {
      guard let a = cal.date(byAdding: .year, value: y, to: now), let b = cal.date(byAdding: .year, value: y + 4, to: now) else { continue }
      for found in events.events(matching: events.predicateForEvents(withStart: a, end: b, calendars: cals)) {
        let key = found.isDetached ? "\(found.calendarItemIdentifier)|\(found.occurrenceDate.map(ms) ?? 0)" : found.calendarItemIdentifier
        if !seen.insert(key).inserted { continue }
        // A repeating one: as it began.
        let e = found.hasRecurrenceRules && !found.isDetached ? (events.calendarItem(withIdentifier: found.calendarItemIdentifier) as? EKEvent ?? found) : found
        guard let start = e.startDate, let end = e.endDate else { continue }
        var m: [String: Any] = ["t": e.title ?? "", "c": e.calendar?.title ?? ""]
        if let l = e.location, !l.isEmpty { m["l"] = l }
        if let n = e.notes, !n.isEmpty { m["n"] = n }
        if let u = e.url { m["u"] = u.absoluteString }
        if e.isAllDay {
          m["sd"] = day.string(from: start)
          m["ed"] = day.string(from: cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: max(start, end.addingTimeInterval(-1)))) ?? end)
        } else {
          m["s"] = ms(start); m["e"] = ms(end)
          if let z = e.timeZone { m["tz"] = z.identifier }
        }
        if !found.isDetached, let r = e.recurrenceRules?.first { m["r"] = rule(r) }
        if let al = e.alarms?.filter({ $0.absoluteDate == nil }), !al.isEmpty { m["al"] = al.map { Int(-$0.relativeOffset / 60) } }
        out.append(m)
      }
    }
    return out
  }

  private static let days = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

  private static func rule(_ r: EKRecurrenceRule) -> String {
    var p = ["FREQ=" + (r.frequency == .daily ? "DAILY" : r.frequency == .weekly ? "WEEKLY" : r.frequency == .monthly ? "MONTHLY" : "YEARLY")]
    if r.interval > 1 { p.append("INTERVAL=\(r.interval)") }
    if let d = r.daysOfTheWeek, !d.isEmpty {
      p.append("BYDAY=" + d.map { ($0.weekNumber == 0 ? "" : "\($0.weekNumber)") + days[$0.dayOfTheWeek.rawValue - 1] }.joined(separator: ","))
    }
    func nums(_ k: String, _ v: [NSNumber]?) { if let v, !v.isEmpty { p.append(k + "=" + v.map { $0.stringValue }.joined(separator: ",")) } }
    nums("BYMONTHDAY", r.daysOfTheMonth); nums("BYMONTH", r.monthsOfTheYear); nums("BYWEEKNO", r.weeksOfTheYear)
    nums("BYYEARDAY", r.daysOfTheYear); nums("BYSETPOS", r.setPositions)
    if let e = r.recurrenceEnd {
      if e.occurrenceCount > 0 {
        p.append("COUNT=\(e.occurrenceCount)")
      } else if let d = e.endDate {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        p.append("UNTIL=" + f.string(from: d))
      }
    }
    return p.joined(separator: ";")
  }

  private static func rule(_ s: String) -> EKRecurrenceRule? {
    var m: [String: String] = [:]
    for x in s.replacingOccurrences(of: "RRULE:", with: "").split(separator: ";") {
      let kv = x.split(separator: "=", maxSplits: 1)
      if kv.count == 2 { m[kv[0].uppercased()] = String(kv[1]) }
    }
    let f: EKRecurrenceFrequency
    switch m["FREQ"] ?? "" {
    case "DAILY": f = .daily
    case "WEEKLY": f = .weekly
    case "MONTHLY": f = .monthly
    case "YEARLY": f = .yearly
    default: return nil
    }
    func nums(_ k: String) -> [NSNumber]? {
      let v = (m[k] ?? "").split(separator: ",").compactMap { Int($0) }.map { NSNumber(value: $0) }
      return v.isEmpty ? nil : v
    }
    let wd: [EKRecurrenceDayOfWeek] = (m["BYDAY"] ?? "").split(separator: ",").compactMap { x in
      guard let i = days.firstIndex(of: String(x.suffix(2))), let d = EKWeekday(rawValue: i + 1) else { return nil }
      let n = Int(x.dropLast(2).replacingOccurrences(of: "+", with: "")) ?? 0
      return f == .weekly || f == .daily || n == 0 ? EKRecurrenceDayOfWeek(d) : EKRecurrenceDayOfWeek(d, weekNumber: n)
    }
    var end: EKRecurrenceEnd?
    if let c = Int(m["COUNT"] ?? ""), c > 0 {
      end = EKRecurrenceEnd(occurrenceCount: c)
    } else if let u = m["UNTIL"] {
      let fm = DateFormatter()
      fm.calendar = Calendar(identifier: .gregorian); fm.locale = Locale(identifier: "en_US_POSIX"); fm.timeZone = TimeZone(identifier: "UTC")
      fm.dateFormat = u.count > 8 ? (u.hasSuffix("Z") ? "yyyyMMdd'T'HHmmss'Z'" : "yyyyMMdd'T'HHmmss") : "yyyyMMdd"
      if let d = fm.date(from: u) { end = EKRecurrenceEnd(end: d) }
    }
    return EKRecurrenceRule(
      recurrenceWith: f, interval: max(1, Int(m["INTERVAL"] ?? "") ?? 1), daysOfTheWeek: wd.isEmpty || f == .daily ? nil : wd,
      daysOfTheMonth: f == .monthly ? nums("BYMONTHDAY") : nil, monthsOfTheYear: f == .yearly ? nums("BYMONTH") : nil,
      weeksOfTheYear: f == .yearly ? nums("BYWEEKNO") : nil, daysOfTheYear: f == .yearly ? nums("BYYEARDAY") : nil,
      setPositions: wd.isEmpty ? nil : nums("BYSETPOS"), end: end)
  }

  /// A calendar / list of our own: on this phone when it has such a place,
  /// else where its others are. Used again the next time.
  private static func own(_ type: EKEntityType, _ title: String) -> EKCalendar? {
    if let c = events.calendars(for: type).first(where: { $0.title == title && $0.allowsContentModifications }) { return c }
    let standard = type == .event ? events.defaultCalendarForNewEvents : events.defaultCalendarForNewReminders()
    var places = events.sources.filter { $0.sourceType == .local }
    if let s = standard?.source { places.append(s) }
    for s in places {
      let c = EKCalendar(for: type, eventStore: events)
      c.title = title
      c.source = s
      if (try? events.saveCalendar(c, commit: true)) != nil { return c }
    }
    return standard
  }

  private static func addEvents(_ items: [[String: Any]], _ title: String) -> Int {
    guard !items.isEmpty, let cal = own(.event, title) else { return 0 }
    var n = 0
    for m in items {
      let e = EKEvent(eventStore: events)
      e.calendar = cal
      e.title = m["t"] as? String ?? ""
      e.location = m["l"] as? String
      e.notes = m["n"] as? String
      if let u = m["u"] as? String { e.url = URL(string: u) }
      if let sd = m["sd"] as? String, let a = day.date(from: sd) {
        e.isAllDay = true
        e.startDate = a
        let end = (m["ed"] as? String).flatMap { day.date(from: $0) } ?? a.addingTimeInterval(86400)
        e.endDate = max(a, end.addingTimeInterval(-1))
      } else if let a = date(m["s"]) {
        e.startDate = a
        e.endDate = max(a, date(m["e"]) ?? a)
        if let z = m["tz"] as? String { e.timeZone = TimeZone(identifier: z) }
      } else { continue }
      if let r = (m["r"] as? String).flatMap({ rule($0) }) { e.addRecurrenceRule(r) }
      for x in (m["al"] as? [NSNumber] ?? []).prefix(5) { e.addAlarm(EKAlarm(relativeOffset: -x.doubleValue * 60)) }
      if (try? events.save(e, span: .futureEvents, commit: false)) != nil { n += 1 }
      if n % 100 == 99 { try? events.commit() }
    }
    do { try events.commit() } catch { return 0 }
    return n
  }

  // MARK: reminders

  private static func readReminders(_ done: @escaping ([[String: Any]]?) -> Void) {
    events.fetchReminders(matching: events.predicateForReminders(in: nil)) { found in
      done(found?.map { r in
        var m: [String: Any] = ["t": r.title ?? "", "c": r.calendar?.title ?? ""]
        if let n = r.notes, !n.isEmpty { m["n"] = n }
        if r.isCompleted { m["x"] = true }
        if r.priority > 0 { m["p"] = r.priority }
        if let d = r.dueDateComponents, let at = Calendar.current.date(from: d) {
          if d.hour == nil { m["dd"] = day.string(from: at) } else { m["d"] = ms(at) }
        }
        if let rr = r.recurrenceRules?.first { m["r"] = rule(rr) }
        return m
      })
    }
  }

  private static func addReminders(_ items: [[String: Any]], _ title: String) -> Int {
    guard !items.isEmpty, let list = own(.reminder, title) else { return 0 }
    var n = 0
    let c = Calendar.current
    for m in items {
      let r = EKReminder(eventStore: events)
      r.calendar = list
      r.title = m["t"] as? String ?? ""
      r.notes = m["n"] as? String
      r.priority = (m["p"] as? NSNumber)?.intValue ?? 0
      if let dd = m["dd"] as? String, let d = day.date(from: dd) {
        r.dueDateComponents = c.dateComponents([.year, .month, .day], from: d)
      } else if let d = date(m["d"]) {
        r.dueDateComponents = c.dateComponents([.year, .month, .day, .hour, .minute], from: d)
        if m["x"] as? Bool != true { r.addAlarm(EKAlarm(absoluteDate: d)) }
      }
      if r.dueDateComponents != nil, let x = (m["r"] as? String).flatMap({ rule($0) }) { r.addRecurrenceRule(x) }
      if m["x"] as? Bool == true { r.isCompleted = true }
      if (try? events.save(r, commit: false)) != nil { n += 1 }
    }
    do { try events.commit() } catch { return 0 }
    return n
  }

  // MARK: folders of the Files app

  enum Folders {
    private static let key = "keepnear.folders"
    static var saved: [[String: Any]] { UserDefaults.standard.array(forKey: key) as? [[String: Any]] ?? [] }

    static func add(_ url: URL) -> [String: String]? {
      let ok = url.startAccessingSecurityScopedResource()
      defer { if ok { url.stopAccessingSecurityScopedResource() } }
      guard let b = try? url.bookmarkData() else { return nil }
      var all = saved
      // The same one again: no second time.
      for f in all {
        if let id = f["id"] as? String, let u = self.url(id), u.standardizedFileURL == url.standardizedFileURL { return ["id": id, "name": f["name"] as? String ?? ""] }
      }
      let id = UUID().uuidString, name = FileManager.default.displayName(atPath: url.path)
      all.append(["id": id, "name": name, "mark": b])
      UserDefaults.standard.set(all, forKey: key)
      return ["id": id, "name": name]
    }

    static func drop(_ id: String) {
      UserDefaults.standard.set(saved.filter { $0["id"] as? String != id }, forKey: key)
    }

    private static func url(_ id: String) -> URL? {
      guard let b = saved.first(where: { $0["id"] as? String == id })?["mark"] as? Data else { return nil }
      var stale = false
      return try? URL(resolvingBookmarkData: b, bookmarkDataIsStale: &stale)
    }

    /// Nil: cannot be opened any more (chosen again).
    static func list(_ id: String) -> [[String: Any]]? {
      guard let root = url(id) else { return nil }
      let ok = root.startAccessingSecurityScopedResource()
      defer { if ok { root.stopAccessingSecurityScopedResource() } }
      let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
      guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return nil }
      let base = root.resolvingSymlinksInPath().pathComponents.count
      var out: [[String: Any]] = []
      for case let u as URL in e {
        var parts = Array(u.resolvingSymlinksInPath().pathComponents.dropFirst(base))
        guard var name = parts.last else { continue }
        // Only in iCloud: ".name.icloud" stands for it.
        let cloud = name.hasPrefix(".") && name.hasSuffix(".icloud")
        if cloud { name = String(name.dropFirst().dropLast(7)); parts[parts.count - 1] = name }
        if name.hasPrefix(".") {
          e.skipDescendants()
          continue
        }
        let v = try? u.resourceValues(forKeys: Set(keys))
        if !cloud && v?.isRegularFile != true { continue }
        var m: [String: Any] = ["rel": parts.joined(separator: "/"), "size": cloud ? 0 : (v?.fileSize ?? 0)]
        m["at"] = v?.contentModificationDate.map(ms) ?? 0
        out.append(m)
        if out.count >= 50000 { break }
      }
      return out
    }

    /// A copy of our own to read (fetched from iCloud first when it must be).
    static func copy(_ id: String, _ rel: String) -> String? {
      guard let root = url(id) else { return nil }
      let ok = root.startAccessingSecurityScopedResource()
      defer { if ok { root.stopAccessingSecurityScopedResource() } }
      let from = root.appendingPathComponent(rel)
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent("move-\(UUID().uuidString)")
      let to = dir.appendingPathComponent(from.lastPathComponent)
      var made = false
      var err: NSError?
      NSFileCoordinator().coordinate(readingItemAt: from, options: .withoutChanges, error: &err) { u in
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        made = (try? FileManager.default.copyItem(at: u, to: to)) != nil
      }
      return made ? to.path : nil
    }
  }
}

final class FolderPicker: NSObject, UIDocumentPickerDelegate {
  private let done: (URL?) -> Void
  init(_ done: @escaping (URL?) -> Void) { self.done = done }

  func show(from top: UIViewController) {
    let p = UIDocumentPickerViewController(documentTypes: ["public.folder"], in: .open)
    p.delegate = self
    top.present(p, animated: true)
  }

  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { done(urls.first) }
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done(nil) }
}
