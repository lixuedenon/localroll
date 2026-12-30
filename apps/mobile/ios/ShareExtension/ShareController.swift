// apps/mobile/ios/ShareExtension/ShareController.swift
import UIKit
import UniformTypeIdentifiers

/// "Keepnear" in the share sheet (beta.243): takes what is shared, opens
/// Keepnear and hands it over there, where the person picks the computers.
///
/// Installed with a free Apple account the two have no shared folder, so it
/// goes over a connection inside the phone (127.0.0.1): only who has the
/// one-time key — it is in the address that opens Keepnear — gets it. A few
/// MB also wait on a pasteboard of our own, in case that does not work.
final class ShareController: UIViewController {
  private let words = UILabel()
  private let turning = UIActivityIndicatorView(style: .large)
  private var door: Door?
  private lazy var folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)")

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemBackground
    let name = UILabel()
    name.text = "Keepnear"
    name.font = .systemFont(ofSize: 24, weight: .heavy)
    words.numberOfLines = 0
    words.textAlignment = .center
    words.textColor = .secondaryLabel
    words.isHidden = true
    turning.startAnimating()
    let s = UIStackView(arrangedSubviews: [name, turning, words])
    s.axis = .vertical
    s.alignment = .center
    s.spacing = 22
    s.translatesAutoresizingMaskIntoConstraints = false
    let close = UIButton(type: .close, primaryAction: UIAction { [weak self] _ in self?.finish() })
    close.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(s)
    view.addSubview(close)
    NSLayoutConstraint.activate([
      s.centerYAnchor.constraint(equalTo: view.centerYAnchor), s.centerXAnchor.constraint(equalTo: view.centerXAnchor),
      s.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -48),
      close.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 14),
      close.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
    ])
    Task { await go() }
  }

  private func finish() {
    door?.close()
    door = nil
    try? FileManager.default.removeItem(at: folder)
    extensionContext?.completeRequest(returningItems: nil)
  }

  private func say(_ key: String) {
    turning.stopAnimating()
    turning.isHidden = true
    words.isHidden = false
    words.text = Words.of(key)
  }

  // ------------------------------------------------------------ taking

  private func go() async {
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let all = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
    var files: [URL] = []
    var text: [String] = []
    for p in all {
      if let u = await file(p) { files.append(u) } else if let t = await string(p) { text.append(t) }
    }
    // A page shared from the browser: its title and its address, once each.
    var said = Set<String>()
    text = text.filter { said.insert($0).inserted }
    guard !files.isEmpty || !text.isEmpty else { return say("failed") }

    let d = Door(files: files, text: text.isEmpty ? nil : text.joined(separator: "\n"))
    door = d
    d.onDone = { [weak self] in DispatchQueue.main.async { self?.finish() } }
    let port = await d.open()
    leaveOnBoard(d)
    // Kept running a little while after Keepnear has come to the front.
    ProcessInfo.processInfo.performExpiringActivity(withReason: "hand over") { over in
      if over { d.over.signal() } else { _ = d.over.wait(timeout: .now() + 120) }
    }
    if await !openKeepnear(port: port, key: d.key) { say("open") }
  }

  /// A photo, video or any file, moved into our folder under its own name.
  private func file(_ p: NSItemProvider) async -> URL? {
    // As it is kept first (HEIC before a converted JPEG).
    let kinds = p.registeredTypeIdentifiers.compactMap { UTType($0) }
    let want = kinds.first { $0.conforms(to: .image) || $0.conforms(to: .movie) }
      ?? kinds.first { $0.conforms(to: .data) && !$0.conforms(to: .plainText) && !$0.conforms(to: .url) && !$0.conforms(to: .propertyList) }
      ?? (p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) ? kinds.first { $0.conforms(to: .data) && !$0.conforms(to: .url) } : nil)
    guard let want else { return nil }
    let into = folder.appendingPathComponent(UUID().uuidString)
    let got: URL? = await withCheckedContinuation { c in
      p.loadFileRepresentation(forTypeIdentifier: want.identifier) { url, _ in
        // The file is gone when this returns.
        guard let url, (try? FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)) != nil else { return c.resume(returning: nil) }
        var name = p.suggestedName ?? url.lastPathComponent
        if (name as NSString).pathExtension.isEmpty { name += ".\(url.pathExtension)" }
        name = name.replacingOccurrences(of: "/", with: "_")
        let to = into.appendingPathComponent(name)
        do {
          do { try FileManager.default.moveItem(at: url, to: to) } catch { try FileManager.default.copyItem(at: url, to: to) }
          c.resume(returning: to)
        } catch { c.resume(returning: nil) }
      }
    }
    if got != nil || !want.conforms(to: .image) { return got }
    // A picture that is no file (a screenshot just taken): as PNG.
    let item: NSSecureCoding? = await withCheckedContinuation { c in
      p.loadItem(forTypeIdentifier: want.identifier, options: nil) { i, _ in c.resume(returning: i) }
    }
    let data = (item as? UIImage)?.pngData() ?? (item as? Data)
    guard let data else { return nil }
    try? FileManager.default.createDirectory(at: into, withIntermediateDirectories: true)
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HHmmss"
    let to = into.appendingPathComponent("\(f.string(from: Date())).png")
    return (try? data.write(to: to)) == nil ? nil : to
  }

  private func string(_ p: NSItemProvider) async -> String? {
    for t in [UTType.url, .plainText, .text] where p.hasItemConformingToTypeIdentifier(t.identifier) {
      let i: NSSecureCoding? = await withCheckedContinuation { c in
        p.loadItem(forTypeIdentifier: t.identifier, options: nil) { i, _ in c.resume(returning: i) }
      }
      if let u = i as? URL {
        if !u.isFileURL { return u.absoluteString }
        if let s = try? String(contentsOf: u, encoding: .utf8) { return s }
      }
      if let s = i as? String, !s.isEmpty { return s }
      if let d = i as? Data, let s = String(data: d, encoding: .utf8), !s.isEmpty { return s }
    }
    return nil
  }

  // ------------------------------------------------------------ handing over

  /// What is small also on our own pasteboard: 4 bytes the length of the
  /// list, the list, then the files one after the other.
  private func leaveOnBoard(_ d: Door) {
    let b = UIPasteboard(name: UIPasteboard.Name("io.github.lixuedenon.localroll.shared"), create: true)
    b?.items = []
    guard d.bytes <= 20 << 20 else { return }
    var out = Data()
    withUnsafeBytes(of: UInt32(d.list.count).bigEndian) { out.append(contentsOf: $0) }
    out.append(d.list)
    for f in d.files {
      guard let x = try? Data(contentsOf: f) else { return }
      out.append(x)
    }
    b?.setItems([["public.data": out]], options: [.localOnly: true, .expirationDate: Date(timeIntervalSinceNow: 600)])
  }

  private func openKeepnear(port: Int, key: String) async -> Bool {
    var at: UIResponder? = self
    while let r = at, !(r is UIApplication) { at = r.next }
    guard let app = at as? UIApplication, let u = URL(string: "keepnear-share://in?port=\(port)&key=\(key)") else { return false }
    return await app.open(u, options: [:])
  }
}

/// Only said when something did not work.
enum Words {
  static func of(_ key: String) -> String {
    let code = Locale.preferredLanguages.first ?? "en"
    let hant = code.hasPrefix("zh-Hant") || code.hasPrefix("zh-TW") || code.hasPrefix("zh-HK")
    let l = hant ? "zh_Hant" : String(code.prefix(2))
    let (open, failed) = all[l] ?? all["en"]!
    return key == "open" ? open : failed
  }

  private static let all: [String: (String, String)] = [
    "en": ("Now open Keepnear to send it.", "This could not be taken over. Please try again."),
    "zh": ("请打开 Keepnear 继续发送。", "没能取到分享的内容，请再试一次。"),
    "zh_Hant": ("請開啟 Keepnear 繼續傳送。", "沒能取得分享的內容，請再試一次。"),
    "ja": ("Keepnear を開いて送信してください。", "受け取れませんでした。もう一度お試しください。"),
    "ko": ("Keepnear를 열어 계속 보내세요.", "가져오지 못했습니다. 다시 시도해 주세요."),
    "de": ("Öffne jetzt Keepnear, um es zu senden.", "Das ließ sich nicht übernehmen. Bitte erneut versuchen."),
    "fr": ("Ouvrez Keepnear pour l’envoyer.", "Impossible de reprendre ce contenu. Réessayez."),
    "es": ("Abre Keepnear para enviarlo.", "No se pudo recibir. Inténtalo de nuevo."),
    "it": ("Apri Keepnear per inviarlo.", "Impossibile riceverlo. Riprova."),
    "pt": ("Abra o Keepnear para enviar.", "Não foi possível receber. Tente de novo."),
    "ru": ("Откройте Keepnear, чтобы отправить.", "Не удалось принять. Попробуйте ещё раз."),
    "ar": ("افتح Keepnear لإرساله.", "تعذّر استلام المحتوى. حاول مرة أخرى."),
    "hi": ("भेजने के लिए Keepnear खोलें।", "यह नहीं लिया जा सका। फिर कोशिश करें।"),
    "id": ("Buka Keepnear untuk mengirimnya.", "Tidak bisa diambil. Coba lagi."),
    "th": ("เปิด Keepnear เพื่อส่งต่อ", "รับเนื้อหาไม่ได้ โปรดลองอีกครั้ง"),
    "tr": ("Göndermek için Keepnear’ı açın.", "Alınamadı. Lütfen yeniden deneyin."),
    "vi": ("Hãy mở Keepnear để gửi.", "Không nhận được. Hãy thử lại."),
  ]
}
