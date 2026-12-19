// Live pixel recoloring for one-file animated WebP avatars.
//
// Mirrors `src/components/avatar-file/recolor.ts` and
// `scripts/tv-face-build-color-skins.py` so shell-recolorable uploaded packs
// respond to the bot's Color swatch identically across Web, iOS, and Mac.

import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

public enum AvatarRecolor {
    public struct RGB: Equatable, Sendable {
        public let r: Double
        public let g: Double
        public let b: Double

        public init(_ r: Double, _ g: Double, _ b: Double) {
            self.r = r
            self.g = g
            self.b = b
        }
    }

    public struct Swatch: Equatable, Sendable {
        public let base: RGB
        public let shadow: RGB
        public let highlight: RGB
        public let redGlyphs: Bool
    }

    public static let swatches: [String: Swatch] = [
        "orange": Swatch(base: RGB(231, 133, 49), shadow: RGB(120, 58, 12), highlight: RGB(255, 198, 130), redGlyphs: false),
        "blue": Swatch(base: RGB(55, 127, 230), shadow: RGB(20, 50, 120), highlight: RGB(150, 200, 255), redGlyphs: false),
        "green": Swatch(base: RGB(0, 153, 87), shadow: RGB(0, 70, 35), highlight: RGB(120, 230, 170), redGlyphs: true),
        "red": Swatch(base: RGB(217, 75, 82), shadow: RGB(110, 20, 25), highlight: RGB(255, 150, 155), redGlyphs: false),
        "purple": Swatch(base: RGB(128, 87, 200), shadow: RGB(55, 30, 100), highlight: RGB(200, 170, 255), redGlyphs: false),
        "cyan": Swatch(base: RGB(14, 165, 198), shadow: RGB(5, 70, 90), highlight: RGB(140, 235, 245), redGlyphs: false),
        "pink": Swatch(base: RGB(216, 79, 139), shadow: RGB(120, 25, 70), highlight: RGB(255, 180, 210), redGlyphs: false),
        "yellow": Swatch(base: RGB(216, 167, 41), shadow: RGB(120, 90, 10), highlight: RGB(255, 230, 130), redGlyphs: false),
        "teal": Swatch(base: RGB(1, 164, 146), shadow: RGB(0, 75, 65), highlight: RGB(120, 230, 215), redGlyphs: false),
        "coral": Swatch(base: RGB(229, 99, 78), shadow: RGB(120, 40, 30), highlight: RGB(255, 180, 160), redGlyphs: false),
        "white": Swatch(base: RGB(232, 234, 237), shadow: RGB(130, 136, 145), highlight: RGB(255, 255, 255), redGlyphs: false),
        "black": Swatch(base: RGB(45, 48, 54), shadow: RGB(16, 18, 22), highlight: RGB(108, 114, 126), redGlyphs: false),
    ]

    private static let redGlyphShadow = RGB(120, 10, 20)
    private static let redGlyphBase = RGB(220, 40, 50)
    private static let redGlyphHighlight = RGB(255, 140, 150)

    public static func isShellPixel(r: UInt8, g: UInt8, b: UInt8, a: UInt8) -> Bool {
        let ri = Int(r), gi = Int(g), bi = Int(b), ai = Int(a)
        guard ai > 20, ri > 60, ri > gi, ri > bi, (ri + gi + bi) > 90 else { return false }
        let (h, s, v) = rgbToHsv(r: Double(r), g: Double(g), b: Double(b))
        return (h < 0.09 || h > 0.95) && s > 0.25 && v > 0.15 && v < 0.98
    }

    public static func isCyanGlyphPixel(r: UInt8, g: UInt8, b: UInt8, a: UInt8) -> Bool {
        guard a > 20, b > 140, g > 100 else { return false }
        let rd = Double(r), gd = Double(g), bd = Double(b)
        return bd > rd * 1.2 && gd > rd * 1.1 && (gd + bd) / 2.0 > rd + 30.0
    }

    private static func rgbToHsv(r: Double, g: Double, b: Double) -> (Double, Double, Double) {
        let rn = r / 255.0, gn = g / 255.0, bn = b / 255.0
        let mx = max(rn, gn, bn)
        let mn = min(rn, gn, bn)
        let df = mx - mn
        var h = 0.0
        if df > 1e-6 {
            if mx == rn {
                h = ((gn - bn) / df).truncatingRemainder(dividingBy: 6.0)
            } else if mx == gn {
                h = (bn - rn) / df + 2.0
            } else {
                h = (rn - gn) / df + 4.0
            }
            if h < 0 { h += 6.0 }
            h /= 6.0
        }
        let s = mx < 1e-6 ? 0.0 : df / mx
        return (h, s, mx)
    }

    private static func interpolate(t: Double, shadow: RGB, base: RGB, highlight: RGB) -> (UInt8, UInt8, UInt8) {
        let c = min(max(t, 0.0), 1.0)
        let r: Double
        let g: Double
        let b: Double
        if c <= 0.5 {
            let k = c * 2.0
            r = shadow.r * (1.0 - k) + base.r * k
            g = shadow.g * (1.0 - k) + base.g * k
            b = shadow.b * (1.0 - k) + base.b * k
        } else {
            let k = (c - 0.5) * 2.0
            r = base.r * (1.0 - k) + highlight.r * k
            g = base.g * (1.0 - k) + highlight.g * k
            b = base.b * (1.0 - k) + highlight.b * k
        }
        return (
            UInt8(min(max(r.rounded(), 0.0), 255.0)),
            UInt8(min(max(g.rounded(), 0.0), 255.0)),
            UInt8(min(max(b.rounded(), 0.0), 255.0))
        )
    }

    /// Recolors an RGBA8 pixel buffer in place.  Returns `true` if any pixel changed.
    @discardableResult
    public static func recolorRGBA(
        _ pixels: inout [UInt8],
        color: String,
        mode: AvatarRecolorable
    ) -> Bool {
        guard mode != .none, let swatch = swatches[color] else { return false }
        let count = pixels.count - (pixels.count % 4)
        guard count > 0 else { return false }

        if mode == .full {
            var changed = false
            var i = 0
            while i < count {
                if pixels[i + 3] > 20 {
                    let lum = (0.299 * Double(pixels[i]) + 0.587 * Double(pixels[i + 1]) + 0.114 * Double(pixels[i + 2])) / 255.0
                    let (nr, ng, nb) = interpolate(t: lum, shadow: swatch.shadow, base: swatch.base, highlight: swatch.highlight)
                    pixels[i] = nr
                    pixels[i + 1] = ng
                    pixels[i + 2] = nb
                    changed = true
                }
                i += 4
            }
            return changed
        }

        var shellIndices: [Int] = []
        var shellValues: [Double] = []
        var cyanIndices: [Int] = []
        var cyanLums: [Double] = []

        var i = 0
        while i < count {
            let r = pixels[i], g = pixels[i + 1], b = pixels[i + 2], a = pixels[i + 3]
            if isShellPixel(r: r, g: g, b: b, a: a) {
                shellIndices.append(i)
                shellValues.append(Double(max(r, g, b)) / 255.0)
            } else if swatch.redGlyphs && isCyanGlyphPixel(r: r, g: g, b: b, a: a) {
                cyanIndices.append(i)
                cyanLums.append((0.299 * Double(r) + 0.587 * Double(g) + 0.114 * Double(b)) / 255.0)
            }
            i += 4
        }

        var changed = false
        if !shellIndices.isEmpty {
            let sorted = shellValues.sorted()
            let vMin = sorted[Int(Double(sorted.count - 1) * 0.05)]
            let vMax = sorted[Int(Double(sorted.count - 1) * 0.95)]
            let span = vMax - vMin + 1e-6
            for (k, idx) in shellIndices.enumerated() {
                let t = (shellValues[k] - vMin) / span
                let (nr, ng, nb) = interpolate(t: t, shadow: swatch.shadow, base: swatch.base, highlight: swatch.highlight)
                pixels[idx] = nr
                pixels[idx + 1] = ng
                pixels[idx + 2] = nb
            }
            changed = true
        }

        if !cyanIndices.isEmpty {
            let minLum = cyanLums.min() ?? 0.0
            let maxLum = cyanLums.max() ?? 1.0
            let span = maxLum - minLum + 1e-6
            for (k, idx) in cyanIndices.enumerated() {
                let t = (cyanLums[k] - minLum) / span
                let (nr, ng, nb) = interpolate(t: t, shadow: redGlyphShadow, base: redGlyphBase, highlight: redGlyphHighlight)
                pixels[idx] = nr
                pixels[idx + 1] = ng
                pixels[idx + 2] = nb
            }
            changed = true
        }

        return changed
    }

    #if canImport(CoreGraphics)
    /// Returns a recolored copy of `image`, or `image` unchanged when `mode == .none`.
    public static func recolorImage(_ image: CGImage, color: String, mode: AvatarRecolorable) -> CGImage {
        guard mode != .none, swatches[color] != nil else { return image }
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return image }
        let bytesPerRow = width * 4
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drew: Bool = buffer.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drew else { return image }
        // CGContext draws into premultipliedLast RGBA8.  Unpremultiply edge
        // pixels before HSV/shell classification and luminance interpolation,
        // then re-premultiply so semi-transparent pixels keep accurate color.
        var i = 0
        while i < buffer.count {
            let a = Int(buffer[i + 3])
            if a > 0 && a < 255 {
                buffer[i] = UInt8(min(255, (Int(buffer[i]) * 255 + a / 2) / a))
                buffer[i + 1] = UInt8(min(255, (Int(buffer[i + 1]) * 255 + a / 2) / a))
                buffer[i + 2] = UInt8(min(255, (Int(buffer[i + 2]) * 255 + a / 2) / a))
            }
            i += 4
        }
        guard recolorRGBA(&buffer, color: color, mode: mode) else { return image }
        i = 0
        while i < buffer.count {
            let a = Int(buffer[i + 3])
            if a > 0 && a < 255 {
                buffer[i] = UInt8((Int(buffer[i]) * a + 127) / 255)
                buffer[i + 1] = UInt8((Int(buffer[i + 1]) * a + 127) / 255)
                buffer[i + 2] = UInt8((Int(buffer[i + 2]) * a + 127) / 255)
            }
            i += 4
        }
        let out: CGImage? = buffer.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress,
                  let ctx = CGContext(
                      data: ptr,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else { return nil }
            return ctx.makeImage()
        }
        return out ?? image
    }
    #endif
}
