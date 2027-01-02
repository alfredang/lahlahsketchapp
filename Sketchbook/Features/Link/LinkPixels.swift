import UIKit

/// A layer as plain RGBA bytes (premultiplied, sRGB, 1 px = 1 canvas point), to
/// find and merge what changed for a side without PencilKit.
struct LinkPixels: @unchecked Sendable {
    let width: Int
    let height: Int
    var bytes: [UInt8]

    struct Rect: Equatable {
        var x = 0, y = 0, w = 0, h = 0
        var isEmpty: Bool { w <= 0 || h <= 0 }
    }

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    /// Differences PNG and premultiplied alpha make on their own.
    static let tolerance = 3

    init(width: Int, height: Int) {
        (self.width, self.height) = (width, height)
        bytes = [UInt8](repeating: 0, count: width * height * 4)
    }

    /// `image` at its own size, drawn to fill `width` × `height`.
    init(_ image: CGImage?, width: Int, height: Int) {
        self.init(width: width, height: height)
        guard let image else { return }
        let (w, h) = (width, height)
        bytes.withUnsafeMutableBytes { p in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                    space: Self.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
            c.setBlendMode(.copy)
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
    }

    /// What a layer looks like by itself: pixels, strokes and its effects.
    static func render(_ layer: Layer, size: CGSize) -> LinkPixels {
        let image = LayerCompositor.renderInLightMode {
            layer.applyingEffects(to: LayerCompositor.renderLayer(layer, size: size))
        }
        return LinkPixels(image.cgImage, width: Int(size.width.rounded()), height: Int(size.height.rounded()))
    }

    /// The smallest rectangle holding every pixel that differs.
    func changed(from old: LinkPixels) -> Rect {
        guard width == old.width, height == old.height else { return Rect(x: 0, y: 0, w: width, h: height) }
        var x0 = width, x1 = -1, y0 = height, y1 = -1
        let row = width * 4
        bytes.withUnsafeBytes { a in
            old.bytes.withUnsafeBytes { b in
                for y in 0..<height {
                    let pa = a.baseAddress! + y * row, pb = b.baseAddress! + y * row
                    if memcmp(pa, pb, row) == 0 { continue }
                    let u = pa.assumingMemoryBound(to: UInt32.self), v = pb.assumingMemoryBound(to: UInt32.self)
                    var l = 0
                    while l < width && u[l] == v[l] { l += 1 }
                    var r = width - 1
                    while r > l && u[r] == v[r] { r -= 1 }
                    x0 = min(x0, l); x1 = max(x1, r)
                    y0 = min(y0, y); y1 = y
                }
            }
        }
        return x1 < 0 ? Rect() : Rect(x: x0, y: y0, w: x1 - x0 + 1, h: y1 - y0 + 1)
    }

    var content: Rect { changed(from: LinkPixels(width: width, height: height)) }

    func png(_ r: Rect) -> Data? {
        var part = self
        return part.bytes.withUnsafeMutableBytes { p -> CGImage? in
            CGContext(data: p.baseAddress! + (r.y * width + r.x) * 4, width: r.w, height: r.h, bitsPerComponent: 8,
                      bytesPerRow: width * 4, space: Self.space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        }.flatMap { UIImage(cgImage: $0).pngData() }
    }

    /// Take the pixels of `patch` that are new compared with `agreed` (what both
    /// sides had), keep everything drawn here since. `agreed` becomes the peer's state.
    mutating func merge(_ patch: LinkPixels, at r: Rect, agreed: inout LinkPixels) {
        let t = Self.tolerance
        for y in max(0, r.y)..<max(0, min(height, r.y + r.h)) {
            for x in max(0, r.x)..<max(0, min(width, r.x + r.w)) {
                let p = ((y - r.y) * patch.width + (x - r.x)) * 4, i = (y * width + x) * 4
                var differs = false
                for c in 0..<4 where abs(Int(patch.bytes[p + c]) - Int(agreed.bytes[i + c])) > t { differs = true }
                guard differs else { continue }
                for c in 0..<4 {
                    bytes[i + c] = patch.bytes[p + c]
                    agreed.bytes[i + c] = patch.bytes[p + c]
                }
            }
        }
    }
}
