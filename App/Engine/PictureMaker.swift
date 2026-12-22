import CoreGraphics
import UIKit

enum PictureMaker {
  /// Longest side sent to the engine. The model's grid follows the photo's own size (a 12 MP photo would be ~12,000
  /// image tokens, past what the phone's GPU allows in one go), so photos are scaled to about 1,700 tokens.
  static let maxSide: CGFloat = 1536

  /// A photo as the engine wants it: upright RGB bytes, plus the processor's grid.
  static func make(from image: UIImage, limits: (lo: Int, hi: Int)) -> (Picture, UIImage)? {
    let size = image.size
    guard size.width > 0, size.height > 0 else { return nil }
    let scale = min(1, maxSide / max(size.width, size.height))
    let w = max(1, Int((size.width * scale).rounded())), h = max(1, Int((size.height * scale).rounded()))

    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let upright = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: format).image { _ in
      image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    guard let cg = upright.cgImage else { return nil }

    var rgba = [UInt8](repeating: 0, count: w * h * 4)
    let drawn: Bool = rgba.withUnsafeMutableBytes { buf in
      guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
      ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { return nil }
    var rgb = Data(count: w * h * 3)
    rgb.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
      let o = out.bindMemory(to: UInt8.self)
      for i in 0..<(w * h) {
        o[i * 3] = rgba[i * 4]
        o[i * 3 + 1] = rgba[i * 4 + 1]
        o[i * 3 + 2] = rgba[i * 4 + 2]
      }
    }
    let g = PictureGrid.grid(w: w, h: h, shortestEdge: limits.lo, longestEdge: limits.hi)
    let thumbSide: CGFloat = 600
    let ts = min(1, thumbSide / CGFloat(max(w, h)))
    let thumb = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(w) * ts, height: CGFloat(h) * ts)).image { _ in
      upright.draw(in: CGRect(x: 0, y: 0, width: CGFloat(w) * ts, height: CGFloat(h) * ts))
    }
    return (Picture(rgb: rgb, w: w, h: h, hb: g.hb, wb: g.wb), thumb)
  }
}
