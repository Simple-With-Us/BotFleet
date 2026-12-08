// The rules the native Mac app's composer follows before a file goes out with
// a message:  what may be attached, what kind it is, and what the person is
// told when it may not.

import XCTest
@testable import CompanionCore

final class MacAttachmentRulesTests: XCTestCase {

    // MARK: - Fixtures

    private func candidate(
        name: String = "notes.txt",
        mime: String = "text/plain",
        byteCount: Int = 128
    ) -> MacAttachmentCandidate {
        MacAttachmentCandidate(name: name, mime: mime, byteCount: byteCount)
    }

    // MARK: - What may be attached

    func testAPictureIsAcceptedAsAnImage() {
        let assessment = MacAttachmentRules.assess(
            candidate(name: "shot.png", mime: "image/png", byteCount: 4_096)
        )
        XCTAssertEqual(assessment, .accepted(kind: .image))
    }

    func testADocumentIsAcceptedAsAFile() {
        XCTAssertEqual(MacAttachmentRules.assess(candidate()), .accepted(kind: .file))
    }

    func testAnImageTypeTheChatCannotDrawIsStillAnImage() {
        // HEIC travels to the harness,  it is only the picture the window
        // cannot draw,  so the kind is still an image.
        let assessment = MacAttachmentRules.assess(
            candidate(name: "photo.heic", mime: "image/heic", byteCount: 4_096)
        )
        XCTAssertEqual(assessment, .accepted(kind: .image))
    }

    // MARK: - What is refused

    func testAnEmptyFileIsRefused() {
        let assessment = MacAttachmentRules.assess(candidate(byteCount: 0))
        XCTAssertEqual(assessment, .refused(reason: "notes.txt is empty."))
    }

    func testAFileOverTheCeilingIsRefusedWithTheCeiling() {
        let assessment = MacAttachmentRules.assess(
            candidate(name: "big.txt", mime: "text/plain", byteCount: 26 * 1_024 * 1_024)
        )
        XCTAssertEqual(assessment, .refused(reason: "big.txt is larger than 25 MB."))
    }

    func testAPictureOverItsOwnCeilingIsRefusedWithItsOwnCeiling() {
        // A picture may be larger than a document may not,  because the
        // picture ceiling is its own.
        let assessment = MacAttachmentRules.assess(
            candidate(name: "big.png", mime: "image/png", byteCount: 11 * 1_024 * 1_024)
        )
        XCTAssertEqual(assessment, .refused(reason: "big.png is larger than 10 MB."))
    }

    func testATypeTheChatCannotCarryIsRefused() {
        let assessment = MacAttachmentRules.assess(
            candidate(name: "thing.bin", mime: "application/x-not-a-chat-type")
        )
        XCTAssertEqual(assessment, .refused(reason: "thing.bin is not a type this chat can send."))
    }

    func testAFileWithNoNameIsRefused() {
        let assessment = MacAttachmentRules.assess(candidate(name: "   "))
        XCTAssertEqual(assessment, .refused(reason: "This file has no name."))
    }

    func testTheTypeIsReadFromTheBytesBeforeTheName() {
        // A picture with a misleading name is still a picture.
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        XCTAssertEqual(MacAttachmentRules.mime(forName: "notes.txt", bytes: png), "image/png")
    }

    func testTheTypeFallsBackToTheName() {
        let text = Data("hello".utf8)
        XCTAssertEqual(MacAttachmentRules.mime(forName: "notes.txt", bytes: text), "text/plain")
    }

    func testTheCeilingIsJudgedFromTheNameAlone() {
        // A picture's ceiling is the smaller one, and it is known before
        // the bytes are read.
        XCTAssertEqual(MacAttachmentRules.ceiling(forName: "shot.png"), ChatAttachments.imageMaxBytes)
        XCTAssertEqual(MacAttachmentRules.ceiling(forName: "notes.txt"), ChatAttachments.fileMaxBytes)
        // A name with no extension travels as the ordinary kind of file.
        XCTAssertEqual(MacAttachmentRules.ceiling(forName: "README"), ChatAttachments.fileMaxBytes)
    }

    func testAFileWithNoNameExtensionTravelsAsTheOrdinaryKindOfFile() {
        let bytes = Data("hello".utf8)
        XCTAssertEqual(MacAttachmentRules.mime(forName: "README", bytes: bytes), "application/octet-stream")
    }
}
