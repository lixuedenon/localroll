// apps/ios-trial/App/KnTrialApp.swift
import Photos
import SwiftUI
import UIKit

@main
struct KnTrialApp: App {
  var body: some Scene { WindowGroup { Page() } }
}

struct Page: View {
  @State private var pc = Store.get("pc") ?? ""
  @State private var log = ""
  @State private var copied = false
  @FocusState private var typing: Bool
  @Environment(\.scenePhase) private var phase

  var body: some View {
    NavigationStack {
      Form {
        Section("第 1 步：电脑地址") {
          TextField("电脑窗口里显示的数字，例如 192.168.1.5", text: $pc)
            .keyboardType(.numbersAndPunctuation).autocorrectionDisabled().textInputAutocapitalization(.never).focused($typing)
          Button("连一下试试") { typing = false; Store.set("pc", pc); Task { await hello() } }.disabled(pc.isEmpty)
        }
        Section("第 2 步：分享菜单") {
          Text("打开相册，选一张照片，点“分享”，在那一排图标里找“Keepnear 测试”，点它。")
          if let f = Store.folder?.appendingPathComponent("shared.jpg"), let i = UIImage(contentsOfFile: f.path) {
            Image(uiImage: i).resizable().scaledToFit().frame(maxHeight: 140)
            Text("上面是从分享菜单收到的照片").font(.footnote).foregroundStyle(.secondary)
          }
        }
        Section("第 3 步：后台自动传") {
          Button("打开自动传") { typing = false; Store.set("pc", pc); Task { await enable() } }.disabled(pc.isEmpty)
          Text("要选“允许完全访问”。然后拍一两张新照片，手机连着家里 Wi-Fi 和充电器，锁屏放着。只会传打开以后新拍的，最多 5 张。").font(.footnote).foregroundStyle(.secondary)
          Button("关掉自动传", role: .destructive) { Task { await disable() } }
        }
        Section("结果（发给 Claude）") {
          Button(copied ? "已复制" : "复制下面的结果") { UIPasteboard.general.string = report(); copied = true }
          Text(log.isEmpty ? "还没有" : log).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
        }
      }
      .navigationTitle("Keepnear 测试")
    }
    .onAppear { Store.log("app", "打开"); look() }
    .onChange(of: phase) { p in if p == .active { look() } }
    .onOpenURL { u in Store.log("app", "分享菜单把我打开了: \(u.host ?? "")"); look() }
  }

  private func look() { copied = false; log = report() }

  private func report() -> String {
    var s = "iOS \(UIDevice.current.systemVersion)\n"
    s += "共享文件夹: \(Store.folder == nil ? "没有" : "有")  钥匙串: \(Store.chainSet("probe", "1"))\n"
    s += "签名: \((Store.rights["com.apple.security.application-groups"] as? [String]) ?? [])\n"
    s += "相册权限: \(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue)\n"
    if #available(iOS 26.1, *) {
      s += "自动传: \(PHPhotoLibrary.shared().uploadJobExtensionEnabled ? "开" : "关")\n"
    } else {
      s += "自动传: 这个 iOS 版本没有（要 26.1 以上）\n"
    }
    return s + Store.logs
  }

  private func hello() async {
    guard let u = Store.url("hello") else { return }
    var r = URLRequest(url: u, timeoutInterval: 8)
    r.httpMethod = "POST"
    r.httpBody = Data("hello".utf8)
    do {
      let (_, a) = try await URLSession.shared.data(for: r)
      Store.log("app", "连上电脑了 \((a as? HTTPURLResponse)?.statusCode ?? 0)")
    } catch { Store.log("app", "连不上电脑: \(Store.why(error))") }
    look()
  }

  private func enable() async {
    let s = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    guard #available(iOS 26.1, *) else { Store.log("app", "iOS 太旧"); return look() }
    guard s == .authorized else { Store.log("app", "没有完全访问相册的权限 (\(s.rawValue))"); return look() }
    Store.set("since", String(Date().timeIntervalSince1970))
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
