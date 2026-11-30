// Mean absolute error between pairs of same-sized pictures, in 8-bit RGB steps (0 = identical, 255 = black vs white).
// Reads "a.png<TAB>b.png" lines on stdin and prints one number per line ("-" when a picture cannot be read).
// Used by tools/golden.sh for information only.
import CoreGraphics
import Foundation
import ImageIO

func rgba(_ path: String) -> (w: Int, h: Int, px: [UInt8])? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let w = img.width, h = img.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let ok = px.withUnsafeMutableBytes { buf -> Bool in
        guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? (w, h, px) : nil
}

while let line = readLine() {
    let p = line.split(separator: "\t").map(String.init)
    guard p.count == 2, let a = rgba(p[0]), let b = rgba(p[1]), a.w == b.w, a.h == b.h else { print("-"); continue }
    var sum = 0
    for i in stride(from: 0, to: a.px.count, by: 4) {
        sum += abs(Int(a.px[i]) - Int(b.px[i])) + abs(Int(a.px[i + 1]) - Int(b.px[i + 1])) + abs(Int(a.px[i + 2]) - Int(b.px[i + 2]))
    }
    print(String(format: "%.3f", Double(sum) / Double(a.w * a.h * 3)))
}
