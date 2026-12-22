import SwiftUI
import Tokenizers
import UIKit

struct Message: Identifiable {
  let id = UUID()
  var role: String
  var text: String = ""
  var thoughts: String = ""
  var thinkingDone = false
  var thoughtSeconds: Double?
  var pictures: [Picture] = []
  var thumbs: [UIImage] = []
  var stats: GenerationStats?
  var streaming = false
  var stopped = false
  var error: String?
  var model: ModelKind?
}

@MainActor
final class ChatModel: ObservableObject {
  @Published var messages: [Message] = []
  @Published var kind: ModelKind { didSet { UserDefaults.standard.set(kind.rawValue, forKey: "kind") } }
  @Published var thinking: Bool { didSet { UserDefaults.standard.set(thinking, forKey: "thinking") } }
  @Published var showSpeed: Bool { didSet { UserDefaults.standard.set(showSpeed, forKey: "showSpeed") } }
  @Published var attachments: [(picture: Picture, thumb: UIImage)] = []
  @Published var busy = false
  @Published var loadingModel = false
  @Published var loadError: String?
  @Published var downloadProgress: [ModelKind: Double] = [:]
  @Published var downloadError: [ModelKind: String] = [:]
  @Published var downloaded: [ModelKind: Bool] = [:]
  @Published var notice: String?

  private var engine: Engine?
  private var engineKind: ModelKind?
  private var tokenizers: [ModelKind: Tokenizer] = [:]
  private var downloads: [ModelKind: Task<Void, Never>] = [:]
  private var stopRequested = false

  nonisolated static let ctx: Int32 = 8192
  nonisolated static let maxPrompt: Int32 = 6144
  nonisolated static let maxReply: Int32 = 4096

  init() {
    let d = UserDefaults.standard
    kind = ModelKind(rawValue: d.string(forKey: "kind") ?? "") ?? .text
    thinking = d.object(forKey: "thinking") as? Bool ?? true
    showSpeed = d.object(forKey: "showSpeed") as? Bool ?? true
    refreshDownloaded()
  }

  var supported: Bool { Engine.deviceSupported }

  func refreshDownloaded() {
    for k in ModelKind.allCases { downloaded[k] = ModelFiles.isDownloaded(k) }
  }

  // MARK: Downloads

  func download(_ k: ModelKind) {
    guard downloads[k] == nil else { return }
    downloadError[k] = nil
    downloadProgress[k] = 0
    UIApplication.shared.isIdleTimerDisabled = true
    downloads[k] = Task { [weak self] in
      let total = Double(max(1, ModelFiles.totalBytes(k)))
      var done: Int64 = 0
      do {
        for f in ModelFiles.wanted(k) {
          if ModelFiles.isReady(k, f.local, f.entry) { done += f.entry.size; continue }
          let dest = ModelFiles.folder(k).appendingPathComponent(f.local)
          let base = done
          let dl = FileDownload(destination: dest) { written in
            Task { @MainActor in self?.downloadProgress[k] = Double(base + written) / total }
          }
          _ = try await dl.start(ModelFiles.releaseBase.appendingPathComponent(f.remote))
          let sha = try await Task.detached(priority: .userInitiated) { try ModelFiles.sha256(of: dest) }.value
          guard sha == f.entry.sha256 else {
            try? FileManager.default.removeItem(at: dest)
            throw EngineError(message: "A file arrived damaged. Tap Download to try again.")
          }
          try ModelFiles.markReady(k, f.local, sha: sha)
          done += f.entry.size
          self?.downloadProgress[k] = Double(done) / total
        }
      } catch is CancellationError {
      } catch {
        self?.downloadError[k] = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      }
      self?.downloads[k] = nil
      self?.downloadProgress[k] = nil
      self?.refreshDownloaded()
      if self?.downloads.isEmpty ?? true { UIApplication.shared.isIdleTimerDisabled = false }
    }
  }

  func cancelDownload(_ k: ModelKind) { downloads[k]?.cancel() }

  func deleteModel(_ k: ModelKind) async {
    if engineKind == k { await unload() }
    tokenizers[k] = nil
    ModelFiles.delete(k)
    refreshDownloaded()
  }

  // MARK: Engine

  private func unload() async {
    let old = engine
    engine = nil
    engineKind = nil
    if let old { _ = try? await EngineThread.shared.run { withExtendedLifetime(old) {} } }
  }

  private func tokenizer(_ k: ModelKind) async throws -> Tokenizer {
    if let t = tokenizers[k] { return t }
    let t = try await AutoTokenizer.from(modelFolder: ModelFiles.folder(k), strict: false)
    tokenizers[k] = t
    return t
  }

  private func ensureEngine(_ k: ModelKind) async throws -> Engine {
    if let engine, engineKind == k { return engine }
    loadingModel = true
    loadError = nil
    defer { loadingModel = false }
    await unload()
    guard let model = ModelFiles.url(k, "model.bin") else { throw EngineError(message: "The model isn't downloaded.") }
    let draft = ModelFiles.url(k, "draft.bin")
    let tower = k == .vision ? ModelFiles.url(k, "tower.bin") : nil
    if k == .vision && tower == nil { throw EngineError(message: "The photo model isn't fully downloaded.") }
    let ctx = ChatModel.ctx, maxPrompt = ChatModel.maxPrompt
    let e = try await EngineThread.shared.run {
      try Engine.open(model: model, draft: draft, tower: tower, ctx: ctx, maxPrompt: maxPrompt)
    }
    engine = e
    engineKind = k
    return e
  }

  /// Loads the current model ahead of the first message, so the first reply is quick.
  func preload() {
    guard supported, downloaded[kind] == true, engineKind != kind, !busy else { return }
    let k = kind
    Task {
      do { _ = try await ensureEngine(k); _ = try await tokenizer(k) } catch {
        loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
      }
    }
  }

  // MARK: Chat

  func newChat() {
    guard !busy else { return }
    messages = []
    attachments = []
  }

  func attach(_ image: UIImage) {
    guard let data = ModelFiles.url(.vision, "processor_config.json").flatMap({ try? Data(contentsOf: $0) }),
          let limits = PictureGrid.limits(processorConfig: data) else {
      notice = "Download the photo model first."
      return
    }
    guard let made = PictureMaker.make(from: image, limits: limits) else { return }
    attachments.append((made.0, made.1))
    if kind != .vision { kind = .vision }
  }

  func stop() { stopRequested = true }

  func send(_ text: String) {
    let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !busy, !text.isEmpty || !attachments.isEmpty else { return }
    if !attachments.isEmpty && kind != .vision { kind = .vision }
    let k = kind
    guard downloaded[k] == true else { notice = "Download \(k.title) first."; return }

    var user = Message(role: "user", text: text)
    user.pictures = attachments.map(\.picture)
    user.thumbs = attachments.map(\.thumb)
    attachments = []
    messages.append(user)
    busy = true
    stopRequested = false

    Task { await reply(k) }
  }

  private func turns(for k: ModelKind) -> [Turn] {
    messages.filter { $0.error == nil && !($0.role == "assistant" && $0.text.isEmpty) }.map {
      Turn(role: $0.role, text: $0.text, pictures: k == .vision ? $0.pictures.count : 0)
    }
  }

  private func reply(_ k: ModelKind) async {
    let think = thinking
    var a = Message(role: "assistant")
    a.streaming = true
    a.model = k
    a.thinkingDone = !think
    messages.append(a)
    let index = messages.count - 1
    defer { busy = false }

    do {
      let tok = try await tokenizer(k)
      let e = try await ensureEngine(k)
      let history = turns(for: k)
      let pictures = k == .vision ? messages.flatMap(\.pictures) : []
      let rendered = k == .vision ? Prompt.vision(history, thinking: think) : Prompt.text(history, thinking: think)
      guard let full = Prompt.expandPictures(rendered, grids: pictures.map { (hb: $0.hb, wb: $0.wb) }) else {
        throw EngineError(message: "Couldn't place the photos in the prompt.")
      }
      let ids = tok.encode(text: full, addSpecialTokens: false).map { Int32($0) }
      guard ids.count <= Int(ChatModel.maxPrompt) else {
        throw EngineError(message: "This chat is too long for the model. Start a new chat.")
      }
      guard let eos = tok.convertTokenToId("<|im_end|>") else { throw EngineError(message: "Tokenizer has no end token.") }
      let thinkEnd = tok.convertTokenToId("</think>") ?? -1
      let eos32 = Int32(eos)
      let maxNew = min(ChatModel.maxReply, ChatModel.ctx - 64 - Int32(ids.count))

      let buffer = TokenBuffer()
      let started = Date()
      var thinkingEndedAt: Date?
      let job = Task.detached(priority: .userInitiated) {
        defer { buffer.finished = true }
        return try await EngineThread.shared.run {
          try e.generate(prompt: ids, pictures: pictures, maxNew: maxNew, eos: eos32, sampling: true) { t in
            if t != eos32 { buffer.append(Int(t)) }
          }
        }
      }
      // Show the reply as it comes.
      var shown = 0
      while true {
        let finished = buffer.finished
        let out = buffer.snapshot()
        if out.count != shown && !stopRequested {
          shown = out.count
          if let cut = think ? out.firstIndex(of: thinkEnd) : nil {
            if thinkingEndedAt == nil { thinkingEndedAt = Date() }
            messages[index].thoughts = tok.decode(tokens: Array(out[..<cut]), skipSpecialTokens: true)
            messages[index].text = tok.decode(tokens: Array(out[(cut + 1)...]), skipSpecialTokens: true)
            messages[index].thinkingDone = true
            messages[index].thoughtSeconds = thinkingEndedAt?.timeIntervalSince(started)
          } else if think {
            messages[index].thoughts = tok.decode(tokens: out, skipSpecialTokens: true)
          } else {
            messages[index].text = tok.decode(tokens: out, skipSpecialTokens: true)
          }
        }
        if stopRequested && !messages[index].stopped { messages[index].stopped = true; messages[index].streaming = false }
        if finished { break }
        try? await Task.sleep(for: .milliseconds(60))
      }
      let stats = try await job.value
      messages[index].stats = stats
      if !messages[index].thinkingDone {  // ran out before the answer
        messages[index].thinkingDone = true
      }
      messages[index].text = messages[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
      messages[index].thoughts = messages[index].thoughts.trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
      messages[index].error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }
    messages[index].streaming = false
  }
}

/// Tokens from the engine thread, read by the UI.
final class TokenBuffer: @unchecked Sendable {
  private let lock = NSLock()
  private var ids: [Int] = []
  private var done = false
  var finished: Bool {
    get { lock.lock(); defer { lock.unlock() }; return done }
    set { lock.lock(); done = newValue; lock.unlock() }
  }
  func append(_ t: Int) { lock.lock(); ids.append(t); lock.unlock() }
  func snapshot() -> [Int] { lock.lock(); defer { lock.unlock() }; return ids }
}
