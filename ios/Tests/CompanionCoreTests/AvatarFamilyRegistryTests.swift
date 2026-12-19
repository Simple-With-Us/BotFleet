import Testing
@testable import CompanionCore

@Suite("AvatarFamilyRegistry")
struct AvatarFamilyRegistryTests {
    @Test("Lists Mascot and TV-Face with expected defaults and skins")
    func listsBuiltInFamilies() {
        #expect(AvatarFamilyRegistry.families.map(\.id) == ["mascot", "tvface"])
        let tvface = AvatarFamilyRegistry.family(id: "tvface")
        #expect(tvface?.defaultRecolorable == .shell)
        #expect(tvface?.skins.count == 12)
        #expect(tvface?.multiGifOnlyStates == ["fleet", "routine", "screen", "git", "webhook"])
        #expect(AvatarFamilyRegistry.family(for: .mascot)?.deliveryFormat == .svgVector)
        #expect(AvatarFamilyRegistry.family(for: .circle) == nil)
    }
}
