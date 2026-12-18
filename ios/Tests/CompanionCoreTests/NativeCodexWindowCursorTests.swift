import Foundation
import XCTest
@testable import CompanionCore

final class NativeCodexWindowCursorTests: XCTestCase {
    private func input(prompt: String = "question", workspace: String = "/fixture", model: String = "fixture", home: String = "/fixture/home",
                       registration: UUID = UUID()) -> TurnInput {
        var input = TurnInput(threadId: "thread", botId: "bot", prompt: prompt, modelId: model,
                              workingDirectory: workspace, environment: ["HOME": home])
        input.macCodexRegistration = registration
        return input
    }

    func testRegistrationRequiresTheInProcessWindowAndDoesNotRoundTrip() throws {
        let fresh = input()
        let driver = UUID()
        let registration = try XCTUnwrap(fresh.macCodexRegistration)
        let scope = try XCTUnwrap(NativeCodexWindowCursor.Scope(fresh, driver: driver))
        let encoded = try JSONEncoder().encode(fresh)
        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains(registration.uuidString))
        let decoded = try JSONDecoder().decode(TurnInput.self, from: encoded)
        XCTAssertNil(NativeCodexWindowCursor.Scope(decoded, driver: driver))
        let prepared = try fresh.withToolPreparation(nil)
        XCTAssertEqual(NativeCodexWindowCursor.Scope(prepared, driver: driver), scope)
        XCTAssertNotEqual(NativeCodexWindowCursor.Scope(fresh, driver: UUID()), scope)
        for changed in [input(), input(workspace: "/next", registration: registration),
                        input(model: "next", registration: registration), input(home: "/new", registration: registration)] {
            XCTAssertNotEqual(NativeCodexWindowCursor.Scope(changed, driver: driver), scope)
        }
        for tag in ["image", "file"] {
            let attached = input(prompt: "<attached-\(tag) path=\"/fixture/private\" />\nQuestion", registration: registration)
            XCTAssertNil(NativeCodexWindowCursor.Scope(attached, driver: driver))
        }
        XCTAssertNil(NativeCodexWindowCursor.Scope(fresh.continuingMacCodex("existing"), driver: driver))
        XCTAssertNil(NativeCodexWindowCursor.Scope(fresh.requiringConfirmedModel(), driver: driver))
    }

    func testOnlyPersonalAccountProofsQualify() throws {
        typealias Attempt = NativeCodexWindowAttempt
        let personal: [String: Any] = ["type": "chatgpt", "email": "alice@example.invalid", "planType": "plus"]
        let proof = try XCTUnwrap(Attempt.personalAccount(["account": personal, "requiresOpenaiAuth": true]))
        XCTAssertEqual(proof.count, 32)
        XCTAssertNil(Attempt.personalAccount(["account": personal, "requiresOpenaiAuth": 1]))
        XCTAssertNil(Attempt.personalAccount(["account": personal, "requiresOpenaiAuth": false]))
        for change: [String: Any] in [["planType": "business"], ["type": "apiKey"], ["email": ""], ["email": NSNull()]] {
            let other = personal.merging(change) { _, value in value }
            XCTAssertNil(Attempt.personalAccount(["account": other, "requiresOpenaiAuth": true]))
        }
        let attempt = Attempt(previous: nil)
        attempt.confirm(account: proof, providerID: "confirmed", turnID: "last")
        let receipt = try XCTUnwrap(attempt.receipt)
        let repeated = Attempt(previous: receipt)
        repeated.confirm(account: proof, providerID: "confirmed", turnID: "last")
        XCTAssertNil(repeated.receipt)
        attempt.invalidate()
        attempt.confirm(account: proof, providerID: "confirmed", turnID: "new")
        XCTAssertNil(attempt.receipt)
    }

    func testStoredMessagesMustBeTheExactPreviousPair() throws {
        let scope = try XCTUnwrap(NativeCodexWindowCursor.Scope(input(), driver: UUID()))
        let cursor = NativeCodexWindowCursor(
            scope: scope, receipt: .init(providerID: "fixture-id", turnID: "last-turn", account: Data([1])),
            promptID: "first", prompt: "original", replyID: "second", reply: "reply"
        )
        func row(_ id: String, _ text: String, thread: String = "thread", leaf: String? = nil) -> MessageRecord {
            MessageRecord(id: id, threadId: thread, role: id == "second" ? "assistant" : "user", kind: "text",
                          content: text, createdAt: 1, activeLeafId: leaf)
        }
        let first = row("first", "original")
        let second = row("second", "reply")
        let last = row("third", "follow-up")
        XCTAssertTrue(cursor.follows([first, second, last], before: "third"))
        for history in [[first, second], [first, second, first], [row("first", "changed"), second, last],
                        [first, row("second", "other"), last], [first, row("second", "reply", thread: "other"), last],
                        [first, row("second", "reply", leaf: "branch"), last]] {
            XCTAssertFalse(cursor.follows(history, before: "third"))
        }
    }
}
