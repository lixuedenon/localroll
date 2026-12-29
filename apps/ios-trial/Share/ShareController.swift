// apps/ios-trial/Share/ShareController.swift
import UIKit
import UniformTypeIdentifiers

/// The share-sheet entry: takes the photo and tries each way to hand it on.
final class ShareController: UIViewController {
  private let text = UILabel()

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    text.numberOfLines = 0
    text.font = .systemFont(ofSize: 16)
    let done = UIButton(type: .system, primaryAction: UIAction(title: "完成") { [weak self] _ in self?.extensionContext?.completeRequest(returningItems: nil) })
    done.titleLabel?.font = .boldSystemFont(ofSize: 18)
    let s = UIStackView(arrangedSubviews: [text, done])
    s.axis = .vertical
    s.spacing = 24
    s.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(s)
    NSLayoutConstraint.activate([
      s.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24), s.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
      s.centerYAnchor.constraint(equalTo: view.centerYAnchor),
    ])
    say("Keepnear 测试：分享菜单能用")
    Task { await go() }
  }

  private func say(_ s: String) {
    text.text = [text.text, s].compactMap { $0 }.joined(separator: "\n")
    Store.log("share", s)
  }

  private func go() async {
    let all = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    say("收到 \(all.count) 项")
    guard let one = all.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) else { return say("里面没有照片") }
    let data: Data? = await withCheckedContinuation { c in
      one.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { d, _ in c.resume(returning: d) }
    }
    guard let data else { return say("照片读不出来") }
    say("照片 \(data.count / 1024) KB")
    if let f = Store.folder {
      let small = UIImage(data: data)?.preparingThumbnail(of: CGSize(width: 800, height: 800))?.jpegData(compressionQuality: 0.8)
      do {
        try (small ?? data).write(to: f.appendingPathComponent("shared.jpg"))
        say("放进共享文件夹：可以")
      } catch { say("放进共享文件夹：不行 \(Store.why(error))") }
    } else { say("放进共享文件夹：没有这个文件夹") }
    if let u = Store.url("share") {
      var r = URLRequest(url: u, timeoutInterval: 15)
      r.httpMethod = "POST"
      do {
        let (_, a) = try await URLSession.shared.upload(for: r, from: data)
        say("直接发到电脑：\((a as? HTTPURLResponse)?.statusCode == 200 ? "可以" : "不行")")
      } catch { say("直接发到电脑：不行 \(Store.why(error))") }
    } else { say("直接发到电脑：不知道电脑地址") }
    // Opening the app itself from here.
    var at: UIResponder? = self
    while let r = at, !(r is UIApplication) { at = r.next }
    guard let app = at as? UIApplication else { return say("打开主程序：找不到路") }
    try? await Task.sleep(nanoseconds: 2_500_000_000) // time to read
    let ok = await app.open(URL(string: "kntrial://share")!, options: [:])
    say("打开主程序：\(ok ? "可以" : "不行")")
  }
}
