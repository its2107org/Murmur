// swift run tokcheck MODELS_DIR   (Prompt.swift is copied in from App/Core before building)
import Foundation
import Tokenizers

let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let probe = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("probe.json"))) as! [String: Any]
var failures = 0
func fail(_ s: String) { failures += 1; print("FAIL: \(s)") }

func tokenizer(_ kind: String) async throws -> Tokenizer {
  let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tok-\(kind)")
  try? FileManager.default.removeItem(at: folder)
  try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
  for f in ["tokenizer.json", "tokenizer_config.json"] {
    try FileManager.default.copyItem(at: dir.appendingPathComponent("\(kind)-\(f)"), to: folder.appendingPathComponent(f))
  }
  return try await AutoTokenizer.from(modelFolder: folder, strict: false)
}

func firstDiff(_ a: String, _ b: String) -> String {
  let x = Array(a), y = Array(b)
  var i = 0
  while i < min(x.count, y.count) && x[i] == y[i] { i += 1 }
  return "at \(i): swift=\(String(x[i..<min(x.count, i + 60)]).debugDescription) python=\(String(y[i..<min(y.count, i + 60)]).debugDescription)"
}

for kind in ["text", "vision"] {
  let tok = try await tokenizer(kind)
  let eos = probe["\(kind)-eos"] as! Int
  if tok.convertTokenToId("<|im_end|>") != eos { fail("\(kind): <|im_end|> id") }
  if tok.convertTokenToId("</think>") != probe["\(kind)-think_end"] as? Int { fail("\(kind): </think> id") }
  for (n, c) in (probe[kind] as! [[String: Any]]).enumerated() {
    let thinking = c["thinking"] as! Bool
    let want = c["ids"] as! [Int]
    var text: String
    var grids: [(hb: Int, wb: Int)] = []
    if kind == "text" {
      let turns = (c["turns"] as! [[String]]).map { Turn(role: $0[0], text: $0[1]) }
      text = Prompt.text(turns, thinking: thinking)
      if text != c["text"] as! String { fail("text case \(n) template \(firstDiff(text, c["text"] as! String))") }
    } else {
      let msgs = c["messages"] as! [[String: Any]]
      let turns: [Turn] = msgs.map { m in
        if let s = m["content"] as? String { return Turn(role: m["role"] as! String, text: s) }
        let items = m["content"] as! [[String: Any]]
        return Turn(role: m["role"] as! String,
                    text: items.compactMap { $0["text"] as? String }.joined(),
                    pictures: items.filter { $0["type"] as? String == "image" }.count)
      }
      let rendered = Prompt.vision(turns, thinking: thinking)
      if rendered != c["rendered"] as! String { fail("vision case \(n) template \(firstDiff(rendered, c["rendered"] as! String))") }
      let g = c["grid"] as! [Int]
      grids = Array(repeating: (hb: g[0], wb: g[1]), count: turns.reduce(0) { $0 + $1.pictures })
      text = Prompt.expandPictures(rendered, grids: grids) ?? ""
    }
    let got = tok.encode(text: text, addSpecialTokens: false)
    if got != want {
      let i = Array(zip(got, want)).firstIndex { $0.0 != $0.1 } ?? min(got.count, want.count)
      fail("\(kind) case \(n) ids differ at \(i) (swift \(got.count) tokens, python \(want.count)): swift \(Array(got[i..<min(got.count, i + 8)])) python \(Array(want[i..<min(want.count, i + 8)]))")
    } else {
      print("ok \(kind) case \(n): \(got.count) tokens")
    }
  }
  // Round trip of a reply with non-English text.
  let sample = "Café — naïve 🙂 日本語 ‘quotes’"
  let rt = tok.decode(tokens: tok.encode(text: sample, addSpecialTokens: false), skipSpecialTokens: true)
  if rt != sample { fail("\(kind) decode round trip: \(rt.debugDescription)") }
}

// The picture grid.
let cfg = try Data(contentsOf: dir.appendingPathComponent("vision-processor_config.json"))
guard let lim = PictureGrid.limits(processorConfig: cfg) else { fail("processor_config limits"); exit(1) }
for (k, v) in probe["grids"] as! [String: [Int]] {
  let p = k.split(separator: "x").map { Int($0)! }
  let g = PictureGrid.grid(w: p[0], h: p[1], shortestEdge: lim.lo, longestEdge: lim.hi)
  if g.hb != v[0] || g.wb != v[1] { fail("grid \(k): swift \(g) python \(v)") } else { print("ok grid \(k) -> \(v)") }
}

print(failures == 0 ? "All prompt checks passed." : "\(failures) check(s) failed.")
exit(failures == 0 ? 0 : 1)
