// apps/ios-trial/Share/ShareController.swift
import Network
import UIKit
import UniformTypeIdentifiers

/// The share-sheet entry: takes the photo and hands it to the app. With a
/// free account there is no shared folder, so two other ways are tried: a
/// pasteboard of our own, and a connection inside the phone (127.0.0.1).
final class ShareController: UIViewController {
  private let text = UILabel()
  private var door: Door?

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
    say("正在交给 Keepnear 测试…")
    Task { await go() }
  }

  private func say(_ s: String) {
    text.text = [text.text, s].compactMap { $0 }.joined(separator: "\n")
    Store.log("share", s)
  }

  private func go() async {
    let all = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    guard let one = all.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }) else { return say("里面没有照片，请选一张照片") }
    let data: Data? = await withCheckedContinuation { c in
      one.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { d, _ in c.resume(returning: d) }
    }
    guard let data else { return say("照片读不出来") }

    let b = UIPasteboard(name: UIPasteboard.Name(Store.board), create: true)
    b?.setData(data, forPasteboardType: "public.data")

    // Waits for the app to fetch it; only who knows the key gets it. Kept
    // running a little while after the app has come to the front.
    let key = UUID().uuidString
    let d = Door(data: data, key: key)
    door = d
    let port = await d.open()
    ProcessInfo.processInfo.performExpiringActivity(withReason: "hand over") { over in
      if over { d.over.signal() } else { _ = d.over.wait(timeout: .now() + 20) }
    }

    var at: UIResponder? = self
    while let r = at, !(r is UIApplication) { at = r.next }
    guard let app = at as? UIApplication else { return say("打开主程序：找不到路") }
    let ok = await app.open(URL(string: "kntrial://share?port=\(port)&key=\(key)&size=\(data.count)")!, options: [:])
    say("打开主程序：\(ok ? "可以" : "不行")")
  }
}

/// One file behind a port of this phone only, for one who has the key.
final class Door: @unchecked Sendable {
  init(data: Data, key: String) {
    self.data = data
    self.key = key
  }

  let data: Data
  let key: String
  let over = DispatchSemaphore(value: 0)
  private var listener: NWListener?
  private let queue = DispatchQueue(label: "door")

  /// The port; 0: could not be opened.
  func open() async -> Int {
    let p = NWParameters.tcp
    p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    guard let l = try? NWListener(using: p) else { return 0 }
    listener = l
    l.newConnectionHandler = { [weak self] c in self?.serve(c) }
    return await withCheckedContinuation { go in
      var told = false
      l.stateUpdateHandler = { s in
        if told { return }
        switch s {
        case .ready:
          told = true
          go.resume(returning: Int(l.port?.rawValue ?? 0))
        case .failed, .cancelled:
          told = true
          go.resume(returning: 0)
        default: break
        }
      }
      l.start(queue: queue)
    }
  }

  private func serve(_ c: NWConnection) {
    c.start(queue: queue)
    c.receive(minimumIncompleteLength: key.utf8.count, maximumLength: key.utf8.count) { [self] d, _, _, _ in
      guard let d, String(data: d, encoding: .utf8) == key else { return c.cancel() }
      c.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] _ in
        queue.asyncAfter(deadline: .now() + 1) { [self] in
          c.cancel()
          listener?.cancel()
          over.signal()
        }
      })
    }
  }
}
