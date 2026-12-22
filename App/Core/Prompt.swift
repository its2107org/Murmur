import Foundation

/// One turn of a conversation. `pictures` user pictures come first in the message, as the photo model expects.
struct Turn: Codable, Equatable, Sendable {
  var role: String  // "user" or "assistant"
  var text: String
  var pictures: Int = 0
}

/// The prompts as Liquid's lfm.py writes them (checked against Python's output on every build, see Checks/).
enum Prompt {
  static let imageMark = "<|vision_start|><|image|><|vision_end|>"

  /// lfm.chat_template: earlier assistant turns without their reasoning, then the generation prompt.
  static func text(_ turns: [Turn], thinking: Bool) -> String {
    var s = "<|startoftext|>"
    for t in turns {
      s += "<|im_start|>\(t.role)\n" + (t.role == "assistant" ? "<think></think>" : "") + t.text + "<|im_end|>\n"
    }
    return s + "<|im_start|>assistant\n" + (thinking ? "<think>" : "<think></think>")
  }

  /// The photo model's chat_template.jinja, rendered for plain turns (pictures first in a user message).
  static func vision(_ turns: [Turn], thinking: Bool) -> String {
    var s = "<|startoftext|>"
    for t in turns {
      let body = String(repeating: imageMark, count: t.pictures) + t.text
      s += "<|im_start|>\(t.role)\n" + (t.role == "assistant" ? "<think></think>" : "") + body + "<|im_end|>\n"
    }
    return s + "<|im_start|>assistant\n" + (thinking ? "<think>" : "<think></think>")
  }

  /// lfm.vl_ids: each picture's <|image|> repeated (hb / 32) (wb / 32) times.
  static func expandPictures(_ rendered: String, grids: [(hb: Int, wb: Int)]) -> String? {
    let parts = rendered.components(separatedBy: imageMark)
    guard parts.count == grids.count + 1 else { return nil }
    var out = parts[0]
    for (g, rest) in zip(grids, parts.dropFirst()) {
      out += "<|vision_start|>" + String(repeating: "<|image|>", count: (g.hb / 32) * (g.wb / 32)) + "<|vision_end|>" + rest
    }
    return out
  }
}

/// lfm.picture_grid: the processor's grid for a w x h picture, in pixels (multiples of 32).
enum PictureGrid {
  static func grid(w: Int, h: Int, shortestEdge lo: Int, longestEdge hi: Int) -> (hb: Int, wb: Int) {
    let f = 32.0
    let W = Double(w), H = Double(h)
    var hb = (H / f).rounded(.toNearestOrEven) * f
    var wb = (W / f).rounded(.toNearestOrEven) * f
    if hb * wb > Double(hi) {
      let beta = (H * W / Double(hi)).squareRoot()
      hb = max(f, (H / beta / f).rounded(.down) * f)
      wb = max(f, (W / beta / f).rounded(.down) * f)
    } else if hb * wb < Double(lo) {
      let beta = (Double(lo) / (H * W)).squareRoot()
      hb = (H * beta / f).rounded(.up) * f
      wb = (W * beta / f).rounded(.up) * f
    }
    return (Int(hb), Int(wb))
  }

  /// processor_config.json's image_processor.size.
  static func limits(processorConfig data: Data) -> (lo: Int, hi: Int)? {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let ip = (root["image_processor"] as? [String: Any]) ?? root
    guard let size = ip["size"] as? [String: Any],
          let lo = (size["shortest_edge"] as? NSNumber)?.intValue,
          let hi = (size["longest_edge"] as? NSNumber)?.intValue else { return nil }
    return (lo, hi)
  }
}
