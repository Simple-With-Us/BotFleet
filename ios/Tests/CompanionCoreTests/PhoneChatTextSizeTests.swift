import Foundation
import Testing

@testable import CompanionCore

/// The iPhone chat text size slice (BF-2770, upstream OpenMausBot v0.1.194).
@Suite("Phone chat text size")
struct PhoneChatTextSizeTests {
    @Test("Medium renders the sizes the transcript used before the setting existed")
    func mediumKeepsTheTranscriptSizes() {
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.body) == 17)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.tableCell) == 15)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.code) == 14)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.diffLine) == 10)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.resultHeader) == 9.5)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.resultCell) == 10)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.thoughtStep) == 11)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.thoughtMarker) == 10)
        #expect(ChatTextSize.medium.points(ChatTextSize.PhoneMetrics.transcriptCaption) == 12)
    }

    @Test("The heading ladder keeps its three steps")
    func headingLadder() {
        #expect(ChatTextSize.PhoneMetrics.heading(level: 1) == 21)
        #expect(ChatTextSize.PhoneMetrics.heading(level: 2) == 19)
        #expect(ChatTextSize.PhoneMetrics.heading(level: 3) == 17)
        #expect(ChatTextSize.PhoneMetrics.heading(level: 4) == 17)
        #expect(ChatTextSize.PhoneMetrics.heading(level: 0) == 21)
    }

    @Test("A bigger choice never renders smaller")
    func theLadderOnlyGrows() {
        let sizes = ChatTextSize.allCases
        let bases = [
            ChatTextSize.PhoneMetrics.body,
            ChatTextSize.PhoneMetrics.tableCell,
            ChatTextSize.PhoneMetrics.code,
            ChatTextSize.PhoneMetrics.diffLine,
            ChatTextSize.PhoneMetrics.thoughtStep
        ]
        for base in bases {
            for (smaller, larger) in zip(sizes, sizes.dropFirst()) {
                #expect(smaller.points(base) < larger.points(base))
            }
        }
    }

    @Test("The four factors are the ones the Mac app and the web renderer use")
    func theFactorsAreShared() {
        #expect(ChatTextSize.small.scale == 0.9)
        #expect(ChatTextSize.medium.scale == 1.0)
        #expect(ChatTextSize.large.scale == 1.15)
        #expect(ChatTextSize.extraLarge.scale == 1.3)
    }

    @Test("The phone reads the one key the setting is stored under")
    func theKeyIsShared() {
        #expect(ChatTextSize.defaultsKey == "botfleet.chat.textSize")
        #expect(ChatTextSize.resolve("large") == .large)
        #expect(ChatTextSize.resolve(nil) == .medium)
        #expect(ChatTextSize.resolve("gigantic") == .medium)
    }
}
