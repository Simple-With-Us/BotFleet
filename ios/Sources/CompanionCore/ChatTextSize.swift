import Foundation
import SwiftUI

/// The reading size a person picks for chat transcript text.
///
/// BotFleet had no appearance setting that carried a text size; upstream
/// OpenMausBot v0.1.194 adds one.  The preference is per device on purpose:
/// a reading size is not account state, so it lives in `UserDefaults` under
/// one key and it never reaches the server.
///
/// The default size returns the semantic fonts the transcript used before
/// this setting existed, so a device that never chooses a size renders
/// exactly as it did, accessibility text scaling included.  Only the three
/// other sizes switch to an explicit scaled size.
public enum ChatTextSize: String, CaseIterable, Sendable, Codable {
    case small
    case medium
    case large
    case extraLarge

    /// The one key the setting is stored under.  Renaming it is a breaking
    /// change, and it is the key the Mac app and the iPhone app both read.
    public static let defaultsKey = "botfleet.chat.textSize"

    /// What a device that has never chosen a size gets.
    public static let defaultValue: ChatTextSize = .medium

    /// The platform's own body size, which every non-default scale multiplies.
    private static var bodyBase: CGFloat {
        #if os(macOS)
        return 13
        #else
        return 17
        #endif
    }

    /// The platform's own `.headline` size.
    private static var headlineBase: CGFloat {
        #if os(macOS)
        return 13
        #else
        return 17
        #endif
    }

    /// The platform's own `.subheadline` size.
    private static var subheadlineBase: CGFloat {
        #if os(macOS)
        return 11
        #else
        return 15
        #endif
    }

    /// The multiplier applied to every transcript font size.
    public var scale: CGFloat {
        switch self {
        case .small: return 0.9
        case .medium: return 1.0
        case .large: return 1.15
        case .extraLarge: return 1.3
        }
    }

    /// A transcript point size at this size.
    ///
    /// The phone multiplies a base point size rather than a semantic font,
    /// because SwiftUI cannot multiply a semantic font and the phone has
    /// to keep Dynamic Type on top of the chosen size.
    public func points(_ base: CGFloat) -> CGFloat {
        base * scale
    }

    /// The base point size one role renders at.
    ///
    /// The base belongs next to the role that uses it, so the two cannot
    /// drift apart.
    public func basePoints(for role: ChatTextRole) -> CGFloat {
        switch role {
        case .messageBody: return PhoneMetrics.body
        case .transcriptCaption: return PhoneMetrics.transcriptCaption
        case .thoughtStep: return PhoneMetrics.thoughtStep
        }
    }

    /// How one role renders at this size, for a reader at this legibility
    /// weight.
    ///
    /// Medium keeps the semantic font the transcript used before the chat
    /// text size existed, so the platform's own Bold Text setting reaches
    /// it.  Every other size needs an explicit weight, and a scaled font
    /// cannot ask the platform for one, so the reader's Bold Text setting
    /// is honored here instead.
    public func plan(for role: ChatTextRole, legibility: ChatTextLegibilityWeight) -> ChatTextFontPlan {
        guard self != .medium else { return .semantic }
        let weight: ChatTextFontWeight = legibility == .increased ? .semibold : .regular
        return .scaled(points: points(basePoints(for: role)), weight: weight)
    }

    /// The iPhone transcript's base point sizes:  the sizes the transcript
    /// used before this setting existed, and the ones Medium renders.
    ///
    /// The Mac's bases live in this file for the same reason.  A base size
    /// belongs next to the factor that multiplies it, so the two cannot
    /// drift apart.
    public enum PhoneMetrics {
        /// The bot's reply body and the human message bubble.
        public static let body: CGFloat = 17
        /// A Markdown table cell.
        public static let tableCell: CGFloat = 15
        /// A fenced code line.
        public static let code: CGFloat = 14
        /// One line of the bot's diff card.
        public static let diffLine: CGFloat = 10
        /// A column name in the bot's result card.
        public static let resultHeader: CGFloat = 9.5
        /// A cell value in the bot's result card.
        public static let resultCell: CGFloat = 10
        /// A step in the bot's reasoning trace.
        public static let thoughtStep: CGFloat = 11
        /// The number beside a step in the bot's reasoning trace.
        public static let thoughtMarker: CGFloat = 10
        /// A secondary line of transcript text, the words a recorded
        /// message carries.
        public static let transcriptCaption: CGFloat = 12

        /// The Markdown heading ladder:  level 1, level 2, then level 3 and
        /// below, which share the body size.
        public static func heading(level: Int) -> CGFloat {
            switch level {
            case ...1: return 21
            case 2: return 19
            default: return 17
            }
        }
    }

    public var displayTitle: String {
        switch self {
        case .small: return "Small"
        case .medium: return "Medium"
        case .large: return "Large"
        case .extraLarge: return "Extra Large"
        }
    }

    /// The size a stored raw value names, or the default when the value is
    /// missing or is not a size this build knows.
    ///
    /// SwiftUI views read the raw value through `@AppStorage(defaultsKey)` and
    /// resolve it here, so changing the setting re-renders the transcript at
    /// once.  Reading `UserDefaults` inside a view body would not: the view
    /// would keep the old size until the next launch.
    public static func resolve(_ raw: String?) -> ChatTextSize {
        guard let raw, let size = ChatTextSize(rawValue: raw) else {
            return defaultValue
        }
        return size
    }

    /// The transcript body font at this size.
    public func bodyFont() -> Font {
        guard self != .medium else { return .body }
        return .system(size: Self.bodyBase * scale)
    }

    /// The transcript body font at this size, for a table header.
    public func boldBodyFont() -> Font {
        guard self != .medium else { return .body.bold() }
        return .system(size: Self.bodyBase * scale, weight: .bold)
    }

    /// The heading font at this size, keeping the existing level ladder.
    ///
    /// The caller adds its own weight, so this returns the size only.
    public func headingFont(level: Int) -> Font {
        guard self != .medium else {
            switch level {
            case 1: return .title2
            case 2: return .title3
            case 3: return .headline
            default: return .subheadline
            }
        }
        let base: CGFloat
        switch level {
        case 1: base = 22
        case 2: base = 20
        case 3: base = Self.headlineBase
        default: base = Self.subheadlineBase
        }
        return .system(size: base * scale)
    }

    /// The fenced-code font at this size.
    public func codeFont() -> Font {
        guard self != .medium else { return .system(.callout, design: .monospaced) }
        return .system(size: (Self.bodyBase - 1) * scale, design: .monospaced)
    }
}
