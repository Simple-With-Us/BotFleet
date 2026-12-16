import XCTest
@testable import CompanionCore

final class ActivityFaceTests: XCTestCase {
    func testRunningShellWearsTheComputerFace() {
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: "Bash", ok: nil),
            "computer"
        )
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: "Read file.ts", ok: nil),
            "searching"
        )
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: "Edit", ok: nil),
            "writing"
        )
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: "Delegated to @Helper", ok: nil),
            "fleet"
        )
    }

    func testUnknownRunningToolWearsTheToolsFace() {
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: "Widget", ok: nil),
            "tools"
        )
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: nil, ok: nil),
            "tools"
        )
    }

    func testFailureIsAlertingAndAFinishedStepLetsGo() {
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: "Bash", ok: false),
            "alerting"
        )
        XCTAssertEqual(
            ActivityFace.liveStateName(kind: "activity", toolName: "error: model unavailable", ok: nil),
            "alerting"
        )
        XCTAssertNil(ActivityFace.liveStateName(kind: "activity", toolName: "Bash", ok: true))
        XCTAssertNil(ActivityFace.liveStateName(kind: "text", toolName: "Bash", ok: nil))
    }
}
