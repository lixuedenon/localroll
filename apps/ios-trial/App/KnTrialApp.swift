// apps/ios-trial/App/KnTrialApp.swift
import Network
import Photos
import SwiftUI
import UIKit

@main
struct KnTrialApp: App {
  var body: some Scene { WindowGroup { Page() } }
}

struct Page: View {
  @State private var pc = Store.pc
  @State private var log = ""
  @State private var copied = false
  @State private var got: [(String, UIImage?)] = []
  @State private var limited = false
  @FocusState private var typing: Bool
  @Environment(\.scenePhase) private var phase

  var body: some View {
    NavigationStack {
      Form {
        Section("测试 1：从相册交过来") {
          Text("相册里选一张照片 → 分享 → Keepnear 测试。会自动回到这里，看下面两行。")
          ForEach(got, id: \.0) { g in
            HStack {
              Text(g.0)
              Spacer()
              if let i = g.1 { Image(uiImage: i).resizable().scaledToFit().frame(height: 64) }
            }
          }
        }
        Section("测试 2：锁屏时自动传") {
          TextField("电脑地址", text: $pc)
            .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never).focused($typing)
          Button("打开自动传") { typing = false; Store.set("pc", pc); Task { await enable() } }.disabled(pc.isEmpty)
          if limited {
            Text("现在只允许了部分照片。请点下面的按钮 → 照片 → 完全访问，再回来点「打开自动传」。").foregroundStyle(.red)
            Button("去设置里改") { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } }
          }
          Text("打开后拍一两张新照片，连着家里 Wi-Fi 和充电器，锁屏放着。会传最近一天的照片，最多 5 张；结果显示在电脑那个窗口里。").font(.footnote).foregroundStyle(.secondary)
          Button("关掉自动传", role: .destructive) { Task { await disable() } }
        }
        Section("结果（发给 Claude）") {
          Button(copied ? "已复制" : "复制下面的结果") { UIPasteboard.general.string = report(); copied = true }
          Text(log.isEmpty ? "还没有" : log).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
        }
      }
      .navigationTitle("Keepnear 测试 2")
    }
    .onAppear { Store.log("app", "打开"); look() }
    .onChange(of: phase) { p in if p == .active { look() } }
    .onOpenURL { u in Task { await take(u) } }
  }

  private func look() { copied = false; log = report() }

  private func report() -> String {
    var s = "第 2 版 iOS \(UIDevice.current.systemVersion)\n"
    for d in ["PlugIns", "Extensions"] {
      let n = (try? FileManager.default.contentsOfDirectory(atPath: Bundle.main.bundleURL.appendingPathComponent(d).path)) ?? []
      s += "\(d): \(n)\n"
    }
    s += "相册权限: \(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)\n"
    if #available(iOS 26.1, *) { s += "自动传: \(PHPhotoLibrary.shared().uploadJobExtensionEnabled ? "开" : "关")\n" }
    return s + Store.logs
  }

  /// From the share sheet: both ways, each on its own.
  private func take(_ u: URL) async {
    let q = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
    func v(_ n: String) -> String { q.first { $0.name == n }?.value ?? "" }
    let size = Int(v("size")) ?? 0
    got = []
    func show(_ name: String, _ d: Data?) {
      let ok = d != nil && d!.count == size
      Store.log("app", "\(name)：\(ok ? "可以" : "不行")，\(d?.count ?? 0) / \(size)")
      got.append(("\(name)：\(ok ? "可以" : "不行")", ok ? UIImage(data: d!) : nil))
    }
    let b = UIPasteboard(name: UIPasteboard.Name(Store.board), create: false)
    show("办法 A 自己的剪贴板", b?.data(forPasteboardType: "public.data"))
    b?.items = []
    show("办法 B 手机内部直接传", await fetch(port: Int(v("port")) ?? 0, key: v("key")))
    look()
  }

  private func fetch(port: Int, key: String) async -> Data? {
    guard port > 0, let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return nil }
    let c = NWConnection(host: "127.0.0.1", port: p, using: .tcp)
    let all = Buffer()
    return await withTaskGroup(of: Data?.self) { g in
      g.addTask {
        await withCheckedContinuation { (go: CheckedContinuation<Data?, Never>) in
          func more() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { d, _, end, e in
              if let d { all.data.append(d) }
              if end || e != nil { go.resume(returning: all.data) } else { more() }
            }
          }
          c.start(queue: .global())
          c.send(content: Data(key.utf8), completion: .contentProcessed { _ in })
          more()
        }
      }
      g.addTask {
        try? await Task.sleep(nanoseconds: 10_000_000_000)
        if !Task.isCancelled { c.cancel() } // ends the other one
        return nil
      }
      let r = await g.next() ?? nil
      g.cancelAll()
      c.cancel()
      return r ?? all.data
    }
  }

  private func enable() async {
    if let u = Store.url("hello") {
      var r = URLRequest(url: u, timeoutInterval: 8)
      r.httpMethod = "POST"
      do {
        _ = try await URLSession.shared.upload(for: r, from: Data("hello".utf8))
        Store.log("app", "连上电脑了")
      } catch { Store.log("app", "连不上电脑: \(Store.why(error))") }
    }
    let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    limited = s != .authorized
    guard #available(iOS 26.1, *) else { Store.log("app", "iOS 太旧"); return look() }
    guard s == .authorized else { Store.log("app", "没有完全访问相册的权限 (\(s.rawValue))"); return look() }
    do {
      try PHPhotoLibrary.shared().setUploadJobExtensionEnabled(true)
      Store.log("app", "自动传已打开")
    } catch { Store.log("app", "打不开自动传: \(Store.why(error))") }
    look()
  }

  private func disable() async {
    if #available(iOS 26.1, *) {
      do {
        try PHPhotoLibrary.shared().setUploadJobExtensionEnabled(false)
        Store.log("app", "自动传已关掉")
      } catch { Store.log("app", "关不掉: \(Store.why(error))") }
    }
    look()
  }
}

final class Buffer: @unchecked Sendable { var data = Data() }
