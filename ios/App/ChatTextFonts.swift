// The transcript's fonts at the reader's chosen chat text size.
//
// The size is read through `@AppStorage`, so choosing a size re-renders
// the transcript at once instead of waiting for the next launch.
//
// Every font here is `.scaled()` (ScaledFont.swift), never a bare
// `.system(size:)`.  A fixed point size does not move when the reader
// changes their text size, so the chat size multiplies the base size and
// Dynamic Type still scales that on top of it.
//
// The base sizes live in `ChatTextSize.PhoneMetrics` in the shared
// core, so the numbers the phone renders at Medium are the numbers the
// transcript used before this setting existed, and a test can hold them.
import SwiftUI
import CompanionCore

/// The iPhone transcript's fonts at one chat text size.
struct ChatTextFonts {
    let size: ChatTextSize

    /// The reader's legibility weight, so the scaled paths can carry the
    /// weight the platform would give a semantic font.
    let legibility: ChatTextLegibilityWeight

    init(size: ChatTextSize, legibility: ChatTextLegibilityWeight) {
        self.size = size
        self.legibility = legibility
    }

    /// The fonts for a stored raw value.  A missing or unknown value is the
    /// default size, which is the size the transcript had before.
    init(rawValue: String, legibility: ChatTextLegibilityWeight) {
        self.size = ChatTextSize.resolve(rawValue)
        self.legibility = legibility
    }

    /// The bot's reply body.
    ///
    /// Medium keeps the exact font the markdown renderer used before this
    /// setting existed, so a phone that never chooses a size renders
    /// exactly as it did.
    var replyBody: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.body), relativeTo: .body)
    }

    /// The human message body.
    ///
    /// Medium keeps `.body`, the semantic font the bubble used before
    /// this setting existed, so the Bold Text accessibility setting keeps
    /// working for a reader who never chooses a size.  A chosen size uses
    /// the same concrete font the bot's reply uses, because SwiftUI cannot
    /// multiply a semantic font, and it carries the reader's Bold Text
    /// weight, because the platform cannot bolden a concrete font.
    var messageBody: Font {
        switch size.plan(for: .messageBody, legibility: legibility) {
        case .semantic: return .body
        case .scaled(let points, let weight): return .scaled(points, weight: weight.fontWeight, relativeTo: .body)
        }
    }

    /// A secondary line of transcript text.
    ///
    /// Medium keeps the semantic font the recorded-message lines used
    /// before this setting existed, for the same reason as the message
    /// body:  the Bold Text accessibility setting reaches a semantic font
    /// and cannot reach a concrete one.  Every other size asks for the
    /// reader's weight by hand, so the setting reaches those too.
    var transcriptCaption: Font {
        switch size.plan(for: .transcriptCaption, legibility: legibility) {
        case .semantic: return .caption
        case .scaled(let points, let weight): return .scaled(points, weight: weight.fontWeight, relativeTo: .caption)
        }
    }

    /// A Markdown heading.  The ladder keeps its three steps, so a heading
    /// never reads the same size as the body.
    func heading(level: Int) -> Font {
        switch level {
        case ...1:
            return .scaled(size.points(ChatTextSize.PhoneMetrics.heading(level: 1)), weight: .semibold, relativeTo: .title2)
        case 2:
            return .scaled(size.points(ChatTextSize.PhoneMetrics.heading(level: 2)), weight: .semibold, relativeTo: .title3)
        default:
            return .scaled(size.points(ChatTextSize.PhoneMetrics.heading(level: 3)), weight: .semibold, relativeTo: .headline)
        }
    }

    /// A Markdown table cell.
    var tableCell: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.tableCell), relativeTo: .subheadline)
    }

    /// A Markdown table header cell.
    var boldTableCell: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.tableCell), weight: .semibold, relativeTo: .subheadline)
    }

    /// A fenced code line.
    var code: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.code), design: .monospaced, relativeTo: .footnote)
    }

    /// One line of the bot's diff card.
    var diffLine: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.diffLine), design: .monospaced, relativeTo: .caption2)
    }

    /// A column name in the bot's result card.
    var resultHeader: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.resultHeader), weight: .heavy, design: .monospaced, relativeTo: .caption2)
    }

    /// A cell value in the bot's result card.
    var resultCell: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.resultCell), design: .monospaced, relativeTo: .caption2)
    }

    /// A step in the bot's reasoning trace.
    ///
    /// Medium keeps the semantic font the trace used before this setting
    /// existed, for the same reason as the message body, and every other
    /// size asks for the reader's weight by hand.
    var thoughtStep: Font {
        switch size.plan(for: .thoughtStep, legibility: legibility) {
        case .semantic: return .caption2
        case .scaled(let points, let weight): return .scaled(points, weight: weight.fontWeight, relativeTo: .caption2)
        }
    }

    /// The number beside a step in the bot's reasoning trace.
    var thoughtMarker: Font {
        .scaled(size.points(ChatTextSize.PhoneMetrics.thoughtMarker), weight: .bold, design: .monospaced, relativeTo: .caption2)
    }
}

private extension ChatTextFontWeight {
    /// The SwiftUI weight for a core weight.
    var fontWeight: Font.Weight {
        switch self {
        case .regular: return .regular
        case .semibold: return .semibold
        }
    }
}
