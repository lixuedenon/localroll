// apps/mobile/ios/ShareExtension/Door.swift
import Foundation
import Network

/// The shared files behind a port of this phone only. Asked with one line,
/// "<key> list", "<key> <number>" or "<key> done"; answered with the bytes.
final class Door: @unchecked Sendable {
  let files: [URL]
  let key = UUID().uuidString
  let list: Data
  let bytes: Int64
  let over = DispatchSemaphore(value: 0)
  var onDone: (() -> Void)?
  private var listener: NWListener?
  private let queue = DispatchQueue(label: "keepnear.door")

  init(files: [URL], text: String?) {
    self.files = files
    var sum: Int64 = 0
    var rows: [[String: Any]] = []
    for f in files {
      let a = try? FileManager.default.attributesOfItem(atPath: f.path)
      let n = (a?[.size] as? NSNumber)?.int64Value ?? 0
      sum += n
      rows.append(["n": f.lastPathComponent, "s": n, "m": ((a?[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970])
    }
    bytes = sum
    var m: [String: Any] = ["files": rows]
    if let text { m["text"] = text }
    list = (try? JSONSerialization.data(withJSONObject: m)) ?? Data()
  }

  /// The port; 0: could not be opened.
  func open() async -> Int {
    let p = NWParameters.tcp
    p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    guard let l = try? NWListener(using: p) else { return 0 }
    listener = l
    l.newConnectionHandler = { [weak self] c in self?.serve(c) }
    return await withCheckedContinuation { go in
      let once = Once()
      l.stateUpdateHandler = { s in
        switch s {
        case .ready: if once.first() { go.resume(returning: Int(l.port?.rawValue ?? 0)) }
        case .failed, .cancelled: if once.first() { go.resume(returning: 0) }
        default: break
        }
      }
      l.start(queue: queue)
    }
  }

  func close() {
    listener?.cancel()
    listener = nil
    over.signal()
  }

  private func serve(_ c: NWConnection) {
    c.start(queue: queue)
    line(c, Data()) { [self] ask in
      let w = ask.split(separator: " ").map(String.init)
      guard w.count == 2, w[0] == key else { return c.cancel() }
      if w[1] == "list" { return end(c, list) }
      if w[1] == "done" {
        end(c, Data("ok".utf8))
        return queue.asyncAfter(deadline: .now() + 0.3) { [self] in onDone?() }
      }
      guard let i = Int(w[1]), files.indices.contains(i), let h = try? FileHandle(forReadingFrom: files[i]) else { return c.cancel() }
      pour(c, h)
    }
  }

  private func line(_ c: NWConnection, _ so: Data, _ go: @escaping (String) -> Void) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 200) { [self] d, _, end, e in
      let all = so + (d ?? Data())
      if let n = all.firstIndex(of: 10) { return go(String(data: all[all.startIndex..<n], encoding: .utf8) ?? "") }
      if end || e != nil || all.count > 200 { return c.cancel() }
      line(c, all, go)
    }
  }

  private func end(_ c: NWConnection, _ d: Data) {
    c.send(content: d, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
  }

  /// Piece by piece: a video never sits in memory.
  private func pour(_ c: NWConnection, _ h: FileHandle) {
    let d = autoreleasepool { (try? h.read(upToCount: 1 << 20)) ?? nil }
    guard let d, !d.isEmpty else {
      try? h.close()
      return end(c, Data())
    }
    c.send(content: d, completion: .contentProcessed { [self] e in
      if e != nil {
        try? h.close()
        return c.cancel()
      }
      pour(c, h)
    })
  }
}

final class Once: @unchecked Sendable {
  private let lock = NSLock()
  private var done = false
  func first() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if done { return false }
    done = true
    return true
  }
}
