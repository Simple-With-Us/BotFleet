import Foundation
import Testing
@testable import CompanionCore
#if canImport(CoreGraphics)
import CoreGraphics
#endif

@Suite("AvatarRecolor")
struct AvatarRecolorTests {
    @Test("Leaves pixels unchanged when mode is none")
    func leavesPixelsAloneForNone() {
        var pixels: [UInt8] = [220, 110, 35, 255, 20, 230, 240, 255]
        let original = pixels
        #expect(!AvatarRecolor.recolorRGBA(&pixels, color: "blue", mode: .none))
        #expect(pixels == original)
    }

    @Test("Shifts shell pixels to blue while preserving cyan glyphs")
    func shellModePreservesCyanGlyphs() {
        var pixels: [UInt8] = [
            220, 110, 35, 255, // orange shell
            20, 230, 240, 255, // cyan glyph
            200, 90, 25, 0,    // transparent
        ]
        #expect(AvatarRecolor.recolorRGBA(&pixels, color: "blue", mode: .shell))
        #expect(pixels[2] > pixels[0])
        #expect(pixels[4] == 20 && pixels[5] == 230 && pixels[6] == 240)
        #expect(pixels[8] == 200 && pixels[11] == 0)
    }

    @Test("Remaps cyan glyphs to red on green skin")
    func greenSkinRemapsCyanToRed() {
        var pixels: [UInt8] = [
            220, 110, 35, 255,
            20, 230, 240, 255,
        ]
        #expect(AvatarRecolor.recolorRGBA(&pixels, color: "green", mode: .shell))
        #expect(pixels[1] > pixels[0])
        #expect(pixels[4] > pixels[6])
    }

    @Test("Full mode tints all opaque pixels and leaves transparent pixels untouched")
    func fullModeTintsOpaquePixels() {
        var pixels: [UInt8] = [128, 128, 128, 255, 128, 128, 128, 0]
        #expect(AvatarRecolor.recolorRGBA(&pixels, color: "red", mode: .full))
        #expect(pixels[0] > pixels[2])
        #expect(pixels[4] == 128 && pixels[7] == 0)
    }

    @Test("Decodes legacy boolean and string AvatarRecolorable values and encodes in BotProfilePatch")
    func codableAndPatchEncoding() throws {
        let decoder = JSONDecoder()
        #expect(try decoder.decode(AvatarRecolorable.self, from: Data("true".utf8)) == .shell)
        #expect(try decoder.decode(AvatarRecolorable.self, from: Data("false".utf8)) == .none)
        #expect(try decoder.decode(AvatarRecolorable.self, from: Data("\"full\"".utf8)) == .full)
        #expect(try decoder.decode(AvatarRecolorable.self, from: Data("\"unknown\"".utf8)) == .none)

        let patchData = try JSONEncoder().encode(BotProfilePatch(recolorable: .shell))
        let object = try #require(JSONSerialization.jsonObject(with: patchData) as? [String: Any])
        #expect(object["recolorable"] as? String == "shell")
    }

    #if canImport(CoreGraphics)
    @Test("Recolors semi-transparent premultiplied shell edge pixels accurately")
    func recolorsSemiTransparentEdgePixel() throws {
        // Straight orange (220, 110, 35) at alpha 128 -> premultiplied (110, 55, 18, 128).
        var src: [UInt8] = [110, 55, 18, 128]
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let inputImage: CGImage = try #require(src.withUnsafeMutableBytes { raw in
            CGContext(
                data: raw.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )?.makeImage()
        })

        let recolored = AvatarRecolor.recolorImage(inputImage, color: "blue", mode: .shell)
        var out: [UInt8] = [0, 0, 0, 0]
        let drew = out.withUnsafeMutableBytes { raw -> Bool in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return false }
            ctx.draw(recolored, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        #expect(drew)
        #expect(out[3] == 128)
        #expect(out[2] > out[0])
        #expect(out[2] <= out[3])
    }
    #endif
}
