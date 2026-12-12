import Foundation

// The reader's legibility weight, and the one decision it drives.
//
// The iOS Bold Text accessibility setting makes the platform render
// semantic text in a heavier weight.  A semantic font carries that on its
// own, because the platform draws it.  A font built from a fixed point
// size does not:  the weight is written into the font, so nothing the
// reader does can change it.
//
// The chat text size setting has to multiply a semantic font, and SwiftUI
// cannot do that, so every size other than Medium renders through a
// scaled font.  That is where Bold Text would have been lost, and this
// file is where the reader's setting is honored instead.

/// The reader's legibility weight, as the platform reports it.
public enum ChatTextLegibilityWeight: String, Sendable, Equatable {
    /// The platform's default weight.
    case standard
    /// The reader turned on Bold Text.
    case increased
}

/// One of the transcript roles that keeps a semantic font at Medium.
///
/// These are the roles whose Medium size is a semantic font, so these are
/// the roles a reader's Bold Text setting used to reach before the chat
/// text size setting existed.
public enum ChatTextRole: String, CaseIterable, Sendable {
    /// The person's message body.
    case messageBody
    /// A secondary line of transcript text.
    case transcriptCaption
    /// A step in the bot's reasoning trace.
    case thoughtStep
}

/// The weight a scaled transcript font uses.
public enum ChatTextFontWeight: String, Sendable, Equatable {
    /// The weight the transcript used before the chat text size setting.
    case regular
    /// The weight the platform gives semantic text when Bold Text is on.
    case semibold
}

/// What one role renders as.
///
/// The decision lives in the shared core rather than in a view because it
/// is the part that has to be right:  a reader who turns on Bold Text
/// must still get bold text at every chat size, and only a test can hold
/// that.
public enum ChatTextFontPlan: Equatable, Sendable {
    /// Keep the semantic font:  the platform applies the reader's own
    /// accessibility settings to it.
    case semantic
    /// An explicit size and weight, because SwiftUI cannot multiply a
    /// semantic font.
    case scaled(points: CGFloat, weight: ChatTextFontWeight)
}

extension ChatTextFontPlan {
    /// The point size this plan renders, or nil when it keeps a semantic
    /// font and the platform decides the size.
    public var points: CGFloat? {
        switch self {
        case .semantic: return nil
        case .scaled(let points, _): return points
        }
    }

    /// The weight this plan renders, or nil when it keeps a semantic font
    /// and the platform decides the weight.
    public var weight: ChatTextFontWeight? {
        switch self {
        case .semantic: return nil
        case .scaled(_, let weight): return weight
        }
    }
}
