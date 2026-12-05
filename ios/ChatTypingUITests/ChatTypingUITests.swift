import XCTest

final class ChatTypingUITests: XCTestCase {
    @MainActor
    func testSoftwareKeyboardKeepsComposerResponsive() {
        continueAfterFailure = false
        executionTimeAllowance = 150

        let app = XCUIApplication()
        app.launchArguments = [
            "-store-preview", "-open-first", "-chat-fixture", "-chat-fixture-settled",
            "-chat-first-keystroke-probe",
        ]
        app.launch()

        let composer = app.textViews["conversation-composer"]
        XCTAssertTrue(composer.waitForExistence(timeout: 10))
        let emptyValue = composer.value as? String ?? ""
        composer.tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10), "The software keyboard must be visible.")

        let transcript = app.scrollViews["conversation-transcript"].staticTexts["Transcript Ready"]
        assertVisible(transcript, description: "The settled transcript")
        assertVisible(composer, description: "The composer")

        XCTContext.runActivity(named: "Tap the first software key") { activity in
            tapKey("a", on: keyboard)
            assertDraft("a", in: composer)
            assertVisible(transcript, description: "The transcript after the first key")
            attachScreenshot(of: app, named: "First Key", to: activity)
        }
        XCTContext.runActivity(named: "Type the next character without sending") { _ in
            tapKey("b", on: keyboard)
            assertDraft("ab", in: composer)
        }
        XCTContext.runActivity(named: "Delete the draft using the software keyboard") { activity in
            tapKey("delete", on: keyboard)
            assertDraft("a", in: composer)
            tapKey("delete", on: keyboard)
            assertDraft(emptyValue, in: composer)
            assertVisible(transcript, description: "The transcript after clearing the draft")
            assertVisible(composer, description: "The emptied composer")
            attachScreenshot(of: app, named: "Draft Cleared", to: activity)
        }
    }

    @MainActor
    private func attachScreenshot(of app: XCUIApplication, named name: String, to activity: XCTActivity) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        activity.add(attachment)
    }

    @MainActor
    private func tapKey(_ name: String, on keyboard: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let matches = NSPredicate(format: "label ==[c] %@ OR identifier ==[c] %@", name, name)
        let key = keyboard.keys.matching(matches).firstMatch
        XCTAssertTrue(key.waitForExistence(timeout: 5), "Expected a software key named \(name).", file: file, line: line)
        XCTAssertTrue(key.isHittable, "The \(name) key must be tappable.", file: file, line: line)
        key.tap()
    }

    @MainActor
    private func assertDraft(_ expected: String, in composer: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let valueMatches = NSPredicate { _, _ in
            let actual = composer.value as? String ?? ""
            return actual.caseInsensitiveCompare(expected) == .orderedSame
        }
        let change = XCTNSPredicateExpectation(predicate: valueMatches, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [change], timeout: 5), .completed,
                       "Expected composer value \(expected.debugDescription).", file: file, line: line)
    }

    @MainActor
    private func assertVisible(_ element: XCUIElement, description: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.wait(for: \.isHittable, toEqual: true, timeout: 5),
                      "\(description) must remain in view.", file: file, line: line)
    }
}
