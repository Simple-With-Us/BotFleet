import Foundation
import Testing

@testable import CompanionCore

/// The iPhone chat text size slice's legibility weight (BF-2783).
///
/// The chat text size setting has to multiply a semantic font, and SwiftUI
/// cannot do that, so every size other than Medium renders through a font
/// with a fixed weight.  These tests hold the one thing that must not slip:
/// a reader who turns on Bold Text still gets bold text at every chat size.
@Suite("Phone chat text legibility weight")
struct PhoneChatTextLegibilityTests {
    @Test("Medium keeps the semantic font at every legibility weight")
    func mediumKeepsTheSemanticFont() {
        for legibility in [ChatTextLegibilityWeight.standard, .increased] {
            #expect(ChatTextSize.medium.plan(for: .messageBody, legibility: legibility) == .semantic)
            #expect(ChatTextSize.medium.plan(for: .transcriptCaption, legibility: legibility) == .semantic)
            #expect(ChatTextSize.medium.plan(for: .thoughtStep, legibility: legibility) == .semantic)
        }
    }

    @Test("Bold Text asks for the heavier weight in every scaled path")
    func boldTextAsksForTheHeavierWeight() {
        for size in ChatTextSize.allCases where size != .medium {
            for role in ChatTextRole.allCases {
                let standard = size.plan(for: role, legibility: .standard)
                let increased = size.plan(for: role, legibility: .increased)
                #expect(standard.weight == .regular)
                #expect(increased.weight == .semibold)
            }
        }
    }

    @Test("The legibility weight never moves the size")
    func theLegibilityWeightNeverMovesTheSize() {
        for size in ChatTextSize.allCases {
            for role in ChatTextRole.allCases {
                let standard = size.plan(for: role, legibility: .standard)
                let increased = size.plan(for: role, legibility: .increased)
                #expect(standard.points == increased.points)
            }
        }
    }

    @Test("The scaled points are the role's base size at that chat size")
    func thePointsAreTheRoleBase() {
        #expect(ChatTextSize.extraLarge.plan(for: .messageBody, legibility: .standard).points == 17 * 1.3)
        #expect(ChatTextSize.extraLarge.plan(for: .transcriptCaption, legibility: .standard).points == 12 * 1.3)
        #expect(ChatTextSize.extraLarge.plan(for: .thoughtStep, legibility: .standard).points == 11 * 1.3)
        #expect(ChatTextSize.small.plan(for: .messageBody, legibility: .increased).points == 17 * 0.9)
        #expect(ChatTextSize.large.plan(for: .thoughtStep, legibility: .increased).points == 11 * 1.15)
    }

    @Test("The three roles keep their own base size")
    func theRolesKeepTheirOwnBase() {
        #expect(ChatTextSize.medium.basePoints(for: .messageBody) == ChatTextSize.PhoneMetrics.body)
        #expect(ChatTextSize.medium.basePoints(for: .transcriptCaption) == ChatTextSize.PhoneMetrics.transcriptCaption)
        #expect(ChatTextSize.medium.basePoints(for: .thoughtStep) == ChatTextSize.PhoneMetrics.thoughtStep)
        #expect(ChatTextSize.medium.basePoints(for: .messageBody) == 17)
        #expect(ChatTextSize.medium.basePoints(for: .transcriptCaption) == 12)
        #expect(ChatTextSize.medium.basePoints(for: .thoughtStep) == 11)
    }
}
