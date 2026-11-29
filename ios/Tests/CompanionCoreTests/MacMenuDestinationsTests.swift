// Where the Mac menu bar's File and Help items lead (BF-2729).
import XCTest
@testable import CompanionCore

final class MacMenuDestinationsTests: XCTestCase {
    func testTheDocumentationIsTheRepositoryOverHTTPS() {
        XCTAssertEqual(MacMenuDestinations.documentation.absoluteString, "https://github.com/Simple-With-Us/BotFleet")
        XCTAssertEqual(MacMenuDestinations.documentation.scheme, "https")
    }
}
