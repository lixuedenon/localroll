// apps/mobile/ios/ShareExtension/try.swift
// Run by CI on a Mac: both sides of handing over what was shared.
import Foundation
import Network

@main
enum Try {
  static func ask(_ port: Int, _ key: String, _ what: String, into: URL? = nil) async -> Data? {
    await withCheckedContinuation { c in
      SharedAsker(UInt16(port), key, what, into: into).go(DispatchQueue(label: "try")) { c.resume(returning: $0) }
    }
  }

  static func main() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let small = dir.appendingPathComponent("照片 1.heic"), none = dir.appendingPathComponent("empty.txt"), big = dir.appendingPathComponent("big.mov")
    try Data("hello".utf8).write(to: small)
    try Data().write(to: none)
    var x = Data(count: 1 << 20)
    x.withUnsafeMutableBytes { for i in 0..<$0.count { $0[i] = UInt8(truncatingIfNeeded: i &* 31) } }
    FileManager.default.createFile(atPath: big.path, contents: nil)
    let h = try FileHandle(forWritingTo: big)
    for _ in 0..<300 { h.write(x) }
    h.write(Data([1, 2, 3]))
    h.closeFile()

    let d = Door(files: [small, none, big], text: "https://example.com")
    var done = false
    d.onDone = { done = true }
    let port = await d.open()
    precondition(port > 0)
    let l = await ask(port, d.key, "list")!
    let m = try JSONSerialization.jsonObject(with: l) as! [String: Any]
    let rows = m["files"] as! [[String: Any]]
    precondition(rows.map { $0["n"] as! String } == ["照片 1.heic", "empty.txt", "big.mov"] && m["text"] as! String == "https://example.com")
    let wrong = await ask(port, "wrong", "list")
    precondition(wrong == nil || wrong!.isEmpty, "a wrong key got something")
    let beyond = await ask(port, d.key, "9")
    precondition(beyond == nil || beyond!.isEmpty)
    let t = Date()
    for (i, f) in [small, none, big].enumerated() {
      let to = dir.appendingPathComponent("out\(i)")
      _ = await ask(port, d.key, "\(i)", into: to)
      precondition(FileManager.default.contentsEqual(atPath: f.path, andPath: to.path), "\(f.lastPathComponent) differs")
    }
    print("300 MB in \(Date().timeIntervalSince(t)) s")
    _ = await ask(port, d.key, "done")
    try await Task.sleep(nanoseconds: 800_000_000)
    precondition(done)
    d.close()
    try await Task.sleep(nanoseconds: 300_000_000)
    let after = await ask(port, d.key, "list")
    precondition(after == nil, "still open")
    print("share sheet: handed over")
  }
}
