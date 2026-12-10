import XCTest
@testable import CompanionCore

final class ComposerReturnKeyTests: XCTestCase {
    func testTheDefaultKeepsTheStandingBehavior() {
        XCTAssertEqual(ComposerReturnKey.defaultValue, .insertsNewLine)
        XCTAssertEqual(ComposerReturnKey.defaultsKey, "botfleet.composer.returnKey")
    }

    func testTitlesNameTheChoicePlainly() {
        XCTAssertEqual(ComposerReturnKey.insertsNewLine.displayTitle, "Return Starts a New Line")
        XCTAssertEqual(ComposerReturnKey.sendsMessage.displayTitle, "Return Sends the Message")
    }

    func testOnlyABareReturnSendsAndOnlyWhenChosen() {
        XCTAssertTrue(ComposerReturnKey.sendsMessage.sendsOnReturn(shiftHeld: false))
        XCTAssertFalse(ComposerReturnKey.sendsMessage.sendsOnReturn(shiftHeld: true))
        XCTAssertFalse(ComposerReturnKey.insertsNewLine.sendsOnReturn(shiftHeld: false))
        XCTAssertFalse(ComposerReturnKey.insertsNewLine.sendsOnReturn(shiftHeld: true))
    }

    func testRawValuesRoundTrip() {
        for value in ComposerReturnKey.allCases {
            XCTAssertEqual(ComposerReturnKey(rawValue: value.rawValue), value)
        }
    }
}
