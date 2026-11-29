// Where the Mac menu bar's File and Help items lead (BF-2729).
import XCTest
@testable import CompanionCore

final class MacMenuDestinationsTests: XCTestCase {
    func testTheDocumentationIsTheProductSiteOverHTTPS() {
        XCTAssertEqual(MacMenuDestinations.documentation.absoluteString, "https://botfleet.app")
        XCTAssertEqual(MacMenuDestinations.documentation.scheme, "https")
    }
}
