import Foundation
import Metal

struct EngineError: Error, LocalizedError {
  let message: String
  var errorDescription: String? { message }
}

/// A picture for the photo model: RGB bytes [h][w][3] and the processor's grid.
struct Picture: Sendable {
  let rgb: Data
  let w, h, hb, wb: Int
}

struct GenerationStats: Sendable {
  var promptTokens = 0
  var tokens = 0
  var prefillMs = 0.0
  var decodeMs = 0.0
  var visionMs = 0.0
  var cycles = 0
  var accepted = 0

  /// Decode speed, tokens per second (the figure Liquid quotes).
  var tokensPerSecond: Double { decodeMs > 0 && tokens > 1 ? Double(tokens - 1) / decodeMs * 1000 : 0 }
  var perVerify: Double { cycles > 0 ? Double(accepted) / Double(cycles) : 0 }
}

/// Liquid's engine (lfm.h). One call at a time; every call runs on the engine's own thread.
final class Engine: @unchecked Sendable {
  static var deviceSupported: Bool {
    guard let d = MTLCreateSystemDefaultDevice() else { return false }
    return d.supportsFamily(.apple10)
  }

  private let handle: OpaquePointer
  let ctx: Int32
  let maxPrompt: Int32
  let hasDraft: Bool
  private var warmed = false

  private init(handle: OpaquePointer, ctx: Int32, maxPrompt: Int32, hasDraft: Bool) {
    self.handle = handle
    self.ctx = ctx
    self.maxPrompt = maxPrompt
    self.hasDraft = hasDraft
  }

  deinit { lfm_close(handle) }

  static let nodes: Int32 = 15

  /// Opens the model (and drafter and vision tower when given). Slow: call it off the main thread.
  static func open(model: URL, draft: URL?, tower: URL?, ctx: Int32, maxPrompt: Int32) throws -> Engine {
    let n = 1024
    var err = [CChar](repeating: 0, count: n)
    guard let h = lfm_open(model.path, draft?.path, ctx, maxPrompt, nodes, &err, n) else {
      throw EngineError(message: String(cString: err))
    }
    let e = Engine(handle: h, ctx: ctx, maxPrompt: maxPrompt, hasDraft: draft != nil)
    if let tower {
      // vision.metal ships in the app and compiles here, as Liquid's own app does.
      guard lfm_open_vision(h, tower.path, Bundle.main.resourcePath, &err, n) == 0 else {
        throw EngineError(message: String(cString: err))
      }
    }
    return e
  }

  private final class Sink {
    let onToken: (Int32) -> Void
    init(_ f: @escaping (Int32) -> Void) { onToken = f }
  }

  /// Decodes up to maxNew tokens or eos. Blocking: call it off the main thread.
  func generate(prompt: [Int32], pictures: [Picture], maxNew: Int32, eos: Int32, sampling: Bool,
                onToken: @escaping (Int32) -> Void) throws -> GenerationStats {
    let n = 1024
    var err = [CChar](repeating: 0, count: n)
    var s = lfm_stats()
    let sink = Sink(onToken)
    let buffers = pictures.map { p -> UnsafeMutablePointer<UInt8> in
      let m = UnsafeMutablePointer<UInt8>.allocate(capacity: p.rgb.count)
      p.rgb.copyBytes(to: m, count: p.rgb.count)
      return m
    }
    defer { buffers.forEach { $0.deallocate() } }
    let pics = zip(pictures, buffers).map {
      lfm_picture(rgb: UnsafePointer($1), w: Int32($0.w), h: Int32($0.h), hb: Int32($0.hb), wb: Int32($0.wb))
    }
    // The model cards' sampling (lfm.SAMPLING): temperature 0.1, top-k 50, repeat penalty 1.1.
    let temp: Float = sampling ? 0.1 : 0
    let penalty: Float = sampling ? 1.1 : 1
    let rc = withExtendedLifetime(sink) {
      lfm_generate(handle, prompt, Int32(prompt.count), pics, Int32(pics.count), maxNew, eos,
                   hasDraft ? Engine.nodes : 1, temp, 50, UInt32.random(in: 1...UInt32(Int32.max)), penalty,
                   warmed ? 0 : 1, { token, user in
        Unmanaged<Sink>.fromOpaque(user!).takeUnretainedValue().onToken(token)
      }, Unmanaged.passUnretained(sink).toOpaque(), &s, &err, n)
    }
    warmed = true
    guard rc == 0 else { throw EngineError(message: String(cString: err)) }
    return GenerationStats(promptTokens: Int(s.prompt_tokens), tokens: Int(s.tokens), prefillMs: s.prefill_ms,
                           decodeMs: s.decode_ms, visionMs: s.vision_ms, cycles: Int(s.cycles), accepted: Int(s.accepted))
  }
}

/// A thread with a big stack for the engine, one job at a time.
final class EngineThread: @unchecked Sendable {
  static let shared = EngineThread()
  private let cond = NSCondition()
  private var jobs: [() -> Void] = []

  private init() {
    let t = Thread { [unowned self] in self.loop() }
    t.stackSize = 16 << 20
    t.qualityOfService = .userInitiated
    t.name = "lfm-engine"
    t.start()
  }

  private func loop() {
    while true {
      cond.lock()
      while jobs.isEmpty { cond.wait() }
      let job = jobs.removeFirst()
      cond.unlock()
      autoreleasepool { job() }
    }
  }

  func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
      cond.lock()
      jobs.append { c.resume(with: Result { try work() }) }
      cond.signal()
      cond.unlock()
    }
  }
}
