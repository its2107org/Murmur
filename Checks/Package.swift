// swift-tools-version: 5.9
// Checks the app's prompts and tokenizer against Liquid's Python (probe.json from the model release).
import PackageDescription

let package = Package(
  name: "Checks",
  platforms: [.macOS(.v14)],
  dependencies: [.package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.0")],
  targets: [
    .executableTarget(name: "tokcheck", dependencies: [.product(name: "Tokenizers", package: "swift-transformers")])
  ]
)
