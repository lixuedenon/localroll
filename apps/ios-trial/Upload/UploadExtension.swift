// apps/ios-trial/Upload/UploadExtension.swift
import ExtensionFoundation
import Foundation
import Photos

/// Run by iOS when it likes: photos of the last day (five at most, over all)
/// are given to iOS to upload to the PC at home. What happens is told in the
/// PC's window: nothing is shared with the app.
@main
final class UploadExtension: PHBackgroundResourceUploadExtension {
  init() {}

  func process() -> PHBackgroundResourceUploadProcessingResult {
    Store.tell("upload", "iOS 叫醒了我")
    let lib = PHPhotoLibrary.shared()
    var sent = Set((Store.get("sent") ?? "").split(separator: "\n").map(String.init))

    let over = PHAssetResourceUploadJob.fetchJobs(action: .acknowledge, options: nil)
    for i in 0..<over.count {
      let j = over.object(at: i)
      Store.tell("upload", "一张结束了，状态 \(j.state.rawValue)\(j.state == .succeeded ? "（成功）" : "")")
      try? lib.performChangesAndWait { PHAssetResourceUploadJobChangeRequest(for: j)?.acknowledge() }
    }
    let again = PHAssetResourceUploadJob.fetchJobs(action: .retry, options: nil)
    for i in 0..<again.count {
      let j = again.object(at: i)
      Store.tell("upload", "一张没传成，再试，状态 \(j.state.rawValue)")
      do {
        try lib.performChangesAndWait { PHAssetResourceUploadJobChangeRequest(for: j)?.retry(destination: nil) }
      } catch { Store.tell("upload", "再试不行: \(Store.why(error))") }
    }

    guard let u = Store.url("photo") else {
      Store.tell("upload", "不知道电脑地址")
      return .completed
    }
    let o = PHFetchOptions()
    o.predicate = NSPredicate(format: "creationDate > %@", Date(timeIntervalSinceNow: -86400) as NSDate)
    o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
    let new = PHAsset.fetchAssets(with: .image, options: o)
    var made = 0
    for i in 0..<new.count where sent.count < 5 {
      let a = new.object(at: i)
      guard !sent.contains(a.localIdentifier), let r = PHAssetResource.assetResources(for: a).first(where: { $0.type == .photo }) else { continue }
      var q = URLRequest(url: u)
      q.httpMethod = "POST"
      q.setValue(r.originalFilename, forHTTPHeaderField: "X-Name")
      do {
        try lib.performChangesAndWait {
          if #available(iOS 26.4, *) {
            _ = PHAssetResourceUploadJobChangeRequest.creationRequestForJob(destination: q, resource: r)
          } else {
            PHAssetResourceUploadJobChangeRequest.createJob(destination: q, resource: r)
          }
        }
        sent.insert(a.localIdentifier)
        made += 1
      } catch {
        Store.tell("upload", "排不进去: \(Store.why(error))")
        break
      }
    }
    Store.set("sent", sent.joined(separator: "\n"))
    Store.tell("upload", "新照片 \(new.count) 张，这次排了 \(made) 张")
    return made > 0 || again.count > 0 ? .processing : .completed
  }

  func notifyTermination() { Store.tell("upload", "iOS 让我停下") }
}
