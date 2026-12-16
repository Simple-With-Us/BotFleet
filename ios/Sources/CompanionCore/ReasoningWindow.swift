import Foundation

/// A bounded view of a live thought stream.  Count a step as soon as its
/// first non-whitespace character arrives, even across delta boundaries.
public struct ReasoningWindow: Sendable, Equatable {
    public struct Step: Identifiable, Sendable, Equatable {
        public let id: Int
        public let text: String
    }

    public static let characterLimit = 2_000
    public private(set) var totalSteps = 0
    public private(set) var clipped = false
    private var insideStep = false
    private var tail = ""

    public init(_ text: String = "") {
        append(text)
    }

    public mutating func append(_ delta: String) {
        guard !delta.isEmpty else { return }
        for character in delta {
            if character.isNewline {
                insideStep = false
            } else if !insideStep && !character.isWhitespace {
                totalSteps += 1
                insideStep = true
            }
        }
        tail.append(delta)
        if let start = tail.index(tail.endIndex, offsetBy: -Self.characterLimit, limitedBy: tail.startIndex),
           start != tail.startIndex {
            clipped = true
            tail = String(tail[start...])
        }
    }

    /// Only the first visible line can be partial.  Count backwards from
    /// the actual last step so scrolling a step out never renumbers the rest.
    public var steps: [Step] {
        let visible = tail.split(whereSeparator: \.isNewline).filter { line in
            line.contains { !$0.isWhitespace }
        }
        let first = totalSteps - visible.count + 1
        return visible.enumerated().map { Step(id: first + $0.offset, text: String($0.element)) }
    }
}
