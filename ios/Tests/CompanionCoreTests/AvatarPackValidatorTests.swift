import Foundation
import Testing
@testable import CompanionCore

@Suite("AvatarPackValidator")
struct AvatarPackValidatorTests {
    private func makeExtendedWebP(manifestJSON: String? = nil) -> Data {
        var chunks: [(String, Data)] = [
            ("VP8X", Data([0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
        ]
        if let manifestJSON, let jsonData = manifestJSON.data(using: .utf8) {
            chunks.append(("AVAT", jsonData))
        }
        chunks.append(("ANIM", Data(repeating: 0, count: 6)))

        var payloadSize: UInt32 = 4 // "WEBP"
        for (_, data) in chunks {
            payloadSize += UInt32(8 + data.count + (data.count % 2))
        }

        var out = Data()
        out.append(contentsOf: Array("RIFF".utf8))
        var leSize = payloadSize.littleEndian
        out.append(Data(bytes: &leSize, count: 4))
        out.append(contentsOf: Array("WEBP".utf8))

        for (fourcc, data) in chunks {
            out.append(contentsOf: Array(fourcc.utf8))
            var len = UInt32(data.count).littleEndian
            out.append(Data(bytes: &len, count: 4))
            out.append(data)
            if data.count % 2 == 1 {
                out.append(0)
            }
        }
        return out
    }

    @Test("Passes a valid 256×256 three-part AVAT pack under 2 MiB")
    func passesValidThreePartPack() {
        let json = """
        {
          "formatVersion": 1,
          "name": "studio-demo",
          "frame": { "width": 256, "height": 256, "count": 40, "delayMs": 83 },
          "restingFrame": 0,
          "states": {
            "*": { "hold": { "from": 0, "to": 9 } },
            "working": {
              "enter": { "from": 10, "to": 19 },
              "hold": { "from": 20, "to": 29 },
              "return": { "from": 30, "to": 39 }
            }
          }
        }
        """
        let report = AvatarPackValidator.validate(data: makeExtendedWebP(manifestJSON: json), fileName: "studio-demo.webp")
        #expect(report.ok)
        #expect(report.isExtendedWebP)
        #expect(report.hasWildcard)
        #expect(report.hasThreePartState)
        #expect(report.rangesValid)
        #expect(report.coveredCoreStates == ["working"])
        #expect(report.unknownStates.isEmpty)
    }

    @Test("Rejects non-WebP data cleanly")
    func rejectsNonWebP() {
        let report = AvatarPackValidator.validate(data: Data([1, 2, 3, 4]), fileName: "bad.png")
        #expect(!report.ok)
        #expect(!report.isWebP)
        #expect(report.checks.first(where: { $0.id == "container" })?.status == .fail)
    }

    @Test("Flags out-of-bounds ranges, missing wildcard, and unknown state names")
    func flagsInvalidRangesAndUnknownStates() {
        let json = """
        {
          "formatVersion": 1,
          "name": "broken-pack",
          "frame": { "width": 256, "height": 256, "count": 20, "delayMs": 83 },
          "restingFrame": 0,
          "states": {
            "working": { "hold": { "from": 0, "to": 24 } },
            "invented_state": { "hold": { "from": 0, "to": 5 } }
          }
        }
        """
        let report = AvatarPackValidator.validate(data: makeExtendedWebP(manifestJSON: json), fileName: "broken.webp")
        #expect(!report.ok)
        #expect(!report.rangesValid)
        #expect(!report.hasWildcard)
        #expect(report.unknownStates == ["invented_state"])
        #expect(report.checks.first(where: { $0.id == "ranges" })?.status == .fail)
        #expect(report.checks.first(where: { $0.id == "wildcard" })?.status == .warn)
        #expect(report.checks.first(where: { $0.id == "vocabulary" })?.status == .warn)
    }
}
