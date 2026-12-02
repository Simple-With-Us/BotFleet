#if os(macOS)
import XCTest
@testable import CompanionCore

/// BF-2743 (BOTFLEET-87):  TCC aborts an app that prompts while another app
/// is its responsible process and that app lacks the usage description, so
/// the voice coordinator only prompts when BotFleet is responsible for itself.
final class MacVoicePrivacyPromptTests: XCTestCase {
    func testAProcessResponsibleForItselfMayPrompt() {
        XCTAssertTrue(MacVoiceCaptureCoordinator.mayPromptForPrivacyAccess(responsiblePid: 4242, ownPid: 4242))
    }

    func testAProcessAnotherAppIsResponsibleForMayNotPrompt() {
        XCTAssertFalse(MacVoiceCaptureCoordinator.mayPromptForPrivacyAccess(responsiblePid: 917, ownPid: 4242))
    }

    func testAnUnknownResponsibleProcessKeepsThePrompt() {
        XCTAssertTrue(MacVoiceCaptureCoordinator.mayPromptForPrivacyAccess(responsiblePid: nil, ownPid: 4242))
        XCTAssertTrue(MacVoiceCaptureCoordinator.mayPromptForPrivacyAccess(responsiblePid: 0, ownPid: 4242))
        XCTAssertTrue(MacVoiceCaptureCoordinator.mayPromptForPrivacyAccess(responsiblePid: -1, ownPid: 4242))
    }

    func testTheLiveLookupAnswersWithoutCrashing() {
        // The test runner may or may not be its own responsible process
        // (Xcode and a terminal both hold responsibility), so only the lookup
        // itself is exercised here.
        _ = MacVoiceCaptureCoordinator.isOwnResponsibleProcess
    }
}
#endif
