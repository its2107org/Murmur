import CryptoKit
import Foundation

enum ModelKind: String, CaseIterable, Identifiable, Codable, Sendable {
  case text, vision
  var id: String { rawValue }

  var title: String { self == .text ? "LFM3 1.7B" : "LFM3-VL 2B" }
  var short: String { self == .text ? "Text" : "Photos" }
  var blurb: String { self == .text ? "Text chat" : "Text and photos" }

  /// Release files for this model, and their names on the phone.
  var files: [(remote: String, local: String)] {
    var f: [(String, String)] = [("model.bin", "model.bin"), ("draft.bin", "draft.bin"),
                                 ("tokenizer.json", "tokenizer.json"), ("tokenizer_config.json", "tokenizer_config.json")]
    if self == .vision { f += [("tower.bin", "tower.bin"), ("processor_config.json", "processor_config.json")] }
    return f.map { (remote: "\(rawValue)-\($0.0)", local: $0.1) }
  }
}

/// manifest.json from the model release, bundled at build time: each file's size and sha256.
struct Manifest: Decodable {
  struct Entry: Decodable { let size: Int64; let sha256: String }
  let files: [String: Entry]

  static let bundled: Manifest? = {
    guard let url = Bundle.main.url(forResource: "manifest", withExtension: "json"),
          let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(Manifest.self, from: data)
  }()
}

enum ModelFiles {
  static let releaseBase = URL(string: "https://github.com/its2107org/murmur/releases/download/lfm3-models-1/")!

  static func folder(_ kind: ModelKind) -> URL {
    let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let url = base.appendingPathComponent("Models/\(kind.rawValue)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    var u = base.appendingPathComponent("Models", isDirectory: true)
    var rv = URLResourceValues()
    rv.isExcludedFromBackup = true
    try? u.setResourceValues(rv)
    return url
  }

  /// The files the release has for this model (the drafter may be missing).
  static func wanted(_ kind: ModelKind) -> [(remote: String, local: String, entry: Manifest.Entry)] {
    guard let m = Manifest.bundled else { return [] }
    return kind.files.compactMap { f in m.files[f.remote].map { (remote: f.remote, local: f.local, entry: $0) } }
  }

  static func totalBytes(_ kind: ModelKind) -> Int64 { wanted(kind).reduce(0) { $0 + $1.entry.size } }

  private static func marker(_ kind: ModelKind, _ local: String) -> URL {
    folder(kind).appendingPathComponent(".\(local).ok")
  }

  static func isReady(_ kind: ModelKind, _ local: String, _ e: Manifest.Entry) -> Bool {
    let f = folder(kind)
    guard let ok = try? String(contentsOf: marker(kind, local), encoding: .utf8), ok == e.sha256 else { return false }
    let size = (try? FileManager.default.attributesOfItem(atPath: f.appendingPathComponent(local).path)[.size] as? Int64) ?? -1
    return size == e.size
  }

  static func isDownloaded(_ kind: ModelKind) -> Bool {
    let w = wanted(kind)
    return !w.isEmpty && w.allSatisfy { isReady(kind, $0.local, $0.entry) }
  }

  static func url(_ kind: ModelKind, _ local: String) -> URL? {
    let u = folder(kind).appendingPathComponent(local)
    return FileManager.default.fileExists(atPath: u.path) ? u : nil
  }

  static func delete(_ kind: ModelKind) {
    try? FileManager.default.removeItem(at: folder(kind))
  }

  static func sha256(of url: URL) throws -> String {
    let h = try FileHandle(forReadingFrom: url)
    defer { try? h.close() }
    var hasher = SHA256()
    while let chunk = try h.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  static func markReady(_ kind: ModelKind, _ local: String, sha: String) throws {
    try sha.write(to: marker(kind, local), atomically: true, encoding: .utf8)
  }
}

/// Downloads one file with progress.
final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
  private var continuation: CheckedContinuation<URL, Error>?
  private let progress: @Sendable (Int64) -> Void
  private let destination: URL
  private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
  private var task: URLSessionDownloadTask?

  init(destination: URL, progress: @escaping @Sendable (Int64) -> Void) {
    self.destination = destination
    self.progress = progress
  }

  func start(_ url: URL) async throws -> URL {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { c in
        continuation = c
        var req = URLRequest(url: url)
        req.timeoutInterval = 120
        task = session.downloadTask(with: req)
        task?.resume()
      }
    } onCancel: { [weak self] in
      self?.task?.cancel()
    }
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                  totalBytesWritten: Int64, totalBytesExpectedToWrite _: Int64) {
    progress(totalBytesWritten)
  }

  func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
    do {
      if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
        throw EngineError(message: "Download failed (\(http.statusCode))")
      }
      try? FileManager.default.removeItem(at: destination)
      try FileManager.default.moveItem(at: location, to: destination)
      continuation?.resume(returning: destination)
    } catch {
      continuation?.resume(throwing: error)
    }
    continuation = nil
    session.finishTasksAndInvalidate()
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error, let c = continuation {
      c.resume(throwing: error)
      continuation = nil
      session.finishTasksAndInvalidate()
    }
  }
}
