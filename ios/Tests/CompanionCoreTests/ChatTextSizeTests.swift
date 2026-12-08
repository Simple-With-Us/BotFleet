import Foundation
import Testing

@testable import CompanionCore

/// The chat text size setting (BF-2770, upstream OpenMausBot v0.1.194).
@Suite("Chat text size")
struct ChatTextSizeTests {
    @Test("A view resolves the raw AppStorage value, missing or unknown")
    func viewResolvesTheRawValue() {
        #expect(ChatTextSize.resolve(nil) == .medium)
        #expect(ChatTextSize.resolve("") == .medium)
        #expect(ChatTextSize.resolve("gigantic") == .medium)
        #expect(ChatTextSize.resolve("large") == .large)
        for size in ChatTextSize.allCases {
            #expect(ChatTextSize.resolve(size.rawValue) == size)
        }
    }

    @Test("Every size is ordered, named, and scales the transcript")
    func sizesAreOrderedAndNamed() {
        let sizes = ChatTextSize.allCases
        #expect(sizes == [.small, .medium, .large, .extraLarge])
        for size in sizes {
            #expect(size.displayTitle.isEmpty == false)
        }
        // The ladder only ever grows, so a bigger choice never reads smaller.
        for (smaller, larger) in zip(sizes, sizes.dropFirst()) {
            #expect(smaller.scale < larger.scale)
        }
        #expect(ChatTextSize.medium.scale == 1.0)
        #expect(ChatTextSize.small.scale > 0)
    }

    @Test("The default size keeps the semantic fonts the transcript used before")
    func defaultSizeKeepsTheSemanticFonts() {
        #expect(ChatTextSize.defaultValue == .medium)
        #expect(ChatTextSize.medium.bodyFont() == .body)
        #expect(ChatTextSize.medium.boldBodyFont() == .body.bold())
        #expect(ChatTextSize.medium.headingFont(level: 1) == .title2)
        #expect(ChatTextSize.medium.headingFont(level: 2) == .title3)
        #expect(ChatTextSize.medium.headingFont(level: 3) == .headline)
        #expect(ChatTextSize.medium.headingFont(level: 4) == .subheadline)
        #expect(ChatTextSize.medium.codeFont() == .system(.callout, design: .monospaced))
        #expect(ChatTextSize.medium.scale == 1.0)
    }

    @Test("A size other than the default still scales every font it owns")
    func otherSizesScaleEveryFont() {
        for size in ChatTextSize.allCases where size != .medium {
            #expect(size.bodyFont() != .body)
            #expect(size.boldBodyFont() != .body.bold())
            #expect(size.headingFont(level: 1) != .title2)
            #expect(size.headingFont(level: 4) != .subheadline)
            #expect(size.codeFont() != .system(.callout, design: .monospaced))
        }
    }

    @Test("The defaults key is the one the setting is stored under")
    func defaultsKeyIsShared() {
        #expect(ChatTextSize.defaultsKey == "botfleet.chat.textSize")
    }
}
