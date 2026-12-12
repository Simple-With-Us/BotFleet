#if DEBUG
// A simulator-only surface that renders the transcript's three scaled roles
// at the sizes and the legibility weights the Bold Text question turns on.
//
// Jet's readback on #2409 asked for the human message body, the recorded
// message captions and the reasoning trace steps compared at Medium and
// Extra Large with Bold Text off and on.  The simulator has no command that
// turns Bold Text on, so this harness sets the same environment value the
// platform publishes when the reader turns it on, and measures what was
// drawn.
//
// The measurement is ink.  A heavier weight covers more of a cell, so the
// count of dark pixels separates a heavier render from a lighter one
// without anyone judging a picture.  Two kinds of cells are drawn.  The
// transcript's own cells are the fonts the transcript draws now.  The
// control cells are the fonts the transcript drew before #2410, at the
// same size, and they are the evidence for the defect:  a scaled font
// cannot be boldened by the platform, so the old path could not follow
// the reader's setting.
//
// The report lands in the app container as a PNG to look at and a JSON file
// the hosted step asserts on, so a wrong answer fails the build instead of
// waiting for someone to notice.
import SwiftUI
import UIKit
import CompanionCore

struct ChatTextLegibilityPreviewHarness: View {
    @State private var summary = "Legibility preview running"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary).font(.caption).foregroundStyle(.secondary)
        }
        .padding()
        .task { await render() }
    }

    /// The words every cell draws, so the only thing that differs between two
    /// cells is the font.
    private static let sample = "Ship it after the tests pass."

    /// The three roles the readback named, with the names a reader would
    /// use for them.
    private static let roles: [(role: ChatTextRole, name: String)] = [
        (.messageBody, "human message body"),
        (.transcriptCaption, "recorded message caption"),
        (.thoughtStep, "reasoning trace step"),
    ]

    /// One rendered cell, with the ink the glyphs covered.
    fileprivate struct Cell {
        let kind: String
        let role: String
        let size: String
        let weight: String
        let ink: Int
        let image: UIImage
    }

    /// One row of the report:  the same surface with the reader's Bold Text
    /// setting off and on.
    fileprivate struct Pair {
        let kind: String
        let role: String
        let size: String
        let off: Cell
        let on: Cell
    }

    @MainActor
    private func render() async {
        var pairs: [Pair] = []

        // The fonts the transcript draws now, at the two sizes the readback
        // named.
        for size in [ChatTextSize.medium, .extraLarge] {
            for (role, name) in Self.roles {
                let off = transcriptCell(role: role, name: name, size: size, legibility: .standard)
                let on = transcriptCell(role: role, name: name, size: size, legibility: .increased)
                pairs.append(Pair(kind: "the transcript now", role: name, size: size.displayTitle, off: off, on: on))
            }
        }

        // The fonts the transcript drew before #2410, at the scaled size.
        // A scaled font pins its weight, so the reader's setting cannot
        // reach it, and the pair with the transcript's own cells is what
        // shows the difference.
        for (role, name) in Self.roles {
            let off = controlCell(role: role, name: name, size: .extraLarge, increased: false)
            let on = controlCell(role: role, name: name, size: .extraLarge, increased: true)
            pairs.append(Pair(kind: "the font from before the legibility fix", role: name, size: ChatTextSize.extraLarge.displayTitle, off: off, on: on))
        }

        // The contract of #2410:  the scaled path carries the reader's
        // weight, so it must render heavier when the setting is on.  This is
        // what the build gates on.
        let scaledPairs = pairs.filter { $0.kind == "the transcript now" && $0.size == ChatTextSize.extraLarge.displayTitle }
        let checks: [String: Bool] = [
            "the scaled chat text path renders heavier when the reader's Bold Text setting is on":
                !scaledPairs.isEmpty && scaledPairs.allSatisfy { $0.on.ink > $0.off.ink },
        ]

        // Reported, not gated:  these two describe what the platform does,
        // and the platform owns both.  At Medium the transcript keeps the
        // semantic font, so the platform's own weight applies there.  The
        // control cells are the pre-fix fonts, and they are the evidence
        // for the defect this change fixed.
        let mediumPairs = pairs.filter { $0.kind == "the transcript now" && $0.size == ChatTextSize.medium.displayTitle }
        let controlPairs = pairs.filter { $0.kind != "the transcript now" }
        let observations: [String: Bool] = [
            "the semantic path at Medium follows the platform's own weight":
                !mediumPairs.isEmpty && mediumPairs.allSatisfy { $0.on.ink >= $0.off.ink },
            "the font the transcript used before the legibility fix does not move when that setting is on":
                !controlPairs.isEmpty && controlPairs.allSatisfy { $0.on.ink == $0.off.ink },
        ]

        let report = Report(pairs: pairs, checks: checks, observations: observations, passed: checks.values.allSatisfy { $0 })
        write(report, sheet: sheet(for: pairs))
        summary = report.passed ? "PASS: the scaled path honors the reader's weight" : "FAIL: the scaled path does not honor the reader's weight"
    }

    /// One cell of the transcript's own fonts, through the same mapping the
    /// transcript uses:  the platform's legibility weight becomes the core
    /// weight, and the core weight becomes the font.
    @MainActor
    private func transcriptCell(role: ChatTextRole, name: String, size: ChatTextSize, legibility: ChatTextLegibilityWeight) -> Cell {
        let fonts = ChatTextFonts(size: size, legibility: legibility)
        let font: Font
        switch role {
        case .messageBody: font = fonts.messageBody
        case .transcriptCaption: font = fonts.transcriptCaption
        case .thoughtStep: font = fonts.thoughtStep
        }
        return cell(kind: "the transcript now", role: name, size: size.displayTitle, weight: legibility == .increased ? "Bold Text on" : "Bold Text off", font: font, increased: legibility == .increased)
    }

    /// One cell of the fonts the transcript drew before #2410, which is the
    /// scaled size with a pinned weight.
    @MainActor
    private func controlCell(role: ChatTextRole, name: String, size: ChatTextSize, increased: Bool) -> Cell {
        let font: Font
        switch role {
        case .messageBody:
            font = .scaled(size.points(size.basePoints(for: .messageBody)), relativeTo: .body)
        case .transcriptCaption:
            font = .scaled(size.points(size.basePoints(for: .transcriptCaption)), relativeTo: .caption)
        case .thoughtStep:
            font = .scaled(size.points(size.basePoints(for: .thoughtStep)), relativeTo: .caption2)
        }
        return cell(kind: "the font from before the legibility fix", role: name, size: size.displayTitle, weight: increased ? "Bold Text on" : "Bold Text off", font: font, increased: increased)
    }

    /// Renders one cell and counts the dark pixels the glyphs cover.
    @MainActor
    private func cell(kind: String, role: String, size: String, weight: String, font: Font, increased: Bool) -> Cell {
        let text = Text(Self.sample)
            .font(font)
            .foregroundStyle(Color.black)
            .frame(width: 420, alignment: .leading)
            .padding(8)
            .background(Color.white)
        let renderer = ImageRenderer(content: text.environment(\.legibilityWeight, increased ? .bold : .regular))
        renderer.scale = 1
        let image = renderer.uiImage ?? UIImage()
        return Cell(kind: kind, role: role, size: size, weight: weight, ink: inkPixels(in: image), image: image)
    }

    /// The dark pixels the glyphs cover, which is how a heavier weight shows
    /// itself in a render.
    private func inkPixels(in image: UIImage) -> Int {
        guard let cg = image.cgImage, cg.width > 0, cg.height > 0 else { return 0 }
        let bytesPerRow = cg.width * 4
        var pixels = [UInt8](repeating: 255, count: bytesPerRow * cg.height)
        pixels.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return }
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        }
        var ink = 0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let red = Int(pixels[index]), green = Int(pixels[index + 1]), blue = Int(pixels[index + 2])
            if (red + green + blue) / 3 < 160 { ink += 1 }
        }
        return ink
    }

    /// The picture a reader looks at:  every pair side by side, each cell
    /// labelled with the setting it was drawn under and the ink it covered.
    private func sheet(for pairs: [Pair]) -> UIImage {
        let margin: CGFloat = 16
        let gap: CGFloat = 14
        let captionHeight: CGFloat = 18
        let headerHeight: CGFloat = 26
        let cellWidths = pairs.map { max($0.off.image.size.width, $0.on.image.size.width) }
        let imageHeights = pairs.map { max($0.off.image.size.height, $0.on.image.size.height) }
        let width = margin * 2 + (cellWidths.max() ?? 0) * 2 + gap
        let height = margin * 2 + pairs.indices.reduce(CGFloat(0)) { $0 + headerHeight + captionHeight + imageHeights[$1] + gap }

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height))
        return renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            var y = margin
            for (index, pair) in pairs.enumerated() {
                let header = "\(pair.kind) — \(pair.role) — \(pair.size)"
                (header as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: [
                    .font: UIFont.boldSystemFont(ofSize: 13), .foregroundColor: UIColor.black,
                ])
                y += headerHeight
                for (column, cell) in [pair.off, pair.on].enumerated() {
                    let x = margin + CGFloat(column) * (cellWidths[index] + gap)
                    let caption = "\(cell.weight) — \(cell.ink) dark pixels"
                    (caption as NSString).draw(at: CGPoint(x: x, y: y), withAttributes: [
                        .font: UIFont.systemFont(ofSize: 11), .foregroundColor: UIColor.darkGray,
                    ])
                    cell.image.draw(in: CGRect(x: x, y: y + captionHeight, width: cell.image.size.width, height: cell.image.size.height))
                }
                y += headerHeight + captionHeight + imageHeights[index] + gap
            }
        }
    }

    /// Writes the report into the app container, where the hosted step picks
    /// it up.
    private func write(_ report: Report, sheet: UIImage) {
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        if let data = sheet.pngData() {
            try? data.write(to: directory.appendingPathComponent("chat-text-legibility.png"), options: .atomic)
        }
        if let data = try? JSONEncoder().encode(report) {
            try? data.write(to: directory.appendingPathComponent("chat-text-legibility.json"), options: .atomic)
        }
    }
}

/// The report the hosted step reads.
private struct Report: Encodable {
    struct Pair: Encodable {
        let kind: String
        let role: String
        let size: String
        let off: Int
        let on: Int
    }

    let pairs: [Pair]
    let checks: [String: Bool]
    let observations: [String: Bool]
    let passed: Bool

    init(pairs: [ChatTextLegibilityPreviewHarness.Pair], checks: [String: Bool], observations: [String: Bool], passed: Bool) {
        self.pairs = pairs.map { Pair(kind: $0.kind, role: $0.role, size: $0.size, off: $0.off.ink, on: $0.on.ink) }
        self.checks = checks
        self.observations = observations
        self.passed = passed
    }
}
#endif
