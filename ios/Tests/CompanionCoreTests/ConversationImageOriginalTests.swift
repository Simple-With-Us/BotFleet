import Foundation
import UniformTypeIdentifiers
import XCTest
@testable import CompanionCore

final class ConversationImageOriginalTests: XCTestCase {
    private let attachmentFilename = "6ed0427d-39d9-4bab-9ad5-49a6c38fc624.gif"
    private let png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGN8kCfGwMDAxMDAwMDAAAARpAFoIsjXiAAAAABJRU5ErkJggg=="

    private func referenceRow(path: String) -> Message {
        var message = Message(id: "original", role: .bot, kind: .text, at: 1)
        message.text = ChatAttachments.composeMessage(text: "", attachments: [.init(kind: .image, path: path)])
        return message
    }

    func testOriginalDocumentPreservesBytesAndDerivesItsTypeFromTheImage() throws {
        let fixtures = [
            "png": png,
            "gif": "R0lGODdhAgACAIEAAOBuFgAAAAAAAAAAACwAAAAAAgACAAAIBgABCAQQEAA7",
            "webp": "UklGRjwAAABXRUJQVlA4IDAAAAAwAgCdASoCAAIAAUAmJaACdLoB+AH4AAYeAAD9xx/7GYgrmvwhf/YOmDLn+GgAAAA=",
        ]
        let row = referenceRow(path: "/fixture/attachments/\(attachmentFilename)")
        let image = try XCTUnwrap(ConversationImage.references(in: row, includesHostedImages: true).first)
        for (fileExtension, encoded) in fixtures {
            let data = try XCTUnwrap(Data(base64Encoded: encoded))
            let document = try XCTUnwrap(ConversationImageOriginalDocument(data))
            XCTAssertEqual(document.bytes, data)
            XCTAssertEqual(document.filename, "Conversation Image.\(fileExtension)")
            XCTAssertEqual(document.contentType.preferredMIMEType, ChatAttachments.mime(forExtension: fileExtension))
            let preview = try XCTUnwrap(ConversationImageOriginalPreview(image, data: data))
            XCTAssertTrue(preview.matches(data))
            for other in fixtures.values where other != encoded {
                XCTAssertFalse(preview.matches(try XCTUnwrap(Data(base64Encoded: other))))
            }
        }
    }

    func testScreenshotsAndInvalidOriginalsCannotBeExported() throws {
        let data = try XCTUnwrap(Data(base64Encoded: png))
        var screenshotRow = Message(id: "screenshot", role: .bot, kind: .screen, at: 1)
        screenshotRow.png = png
        let screenshot = try XCTUnwrap(ConversationImage.references(in: screenshotRow, includesHostedImages: true).first)
        XCTAssertNil(ConversationImageOriginalPreview(screenshot, data: data))
        for bytes in [Data(), Data("<svg></svg>".utf8), Data(data.prefix(8)), data + Data(count: ChatAttachments.imageMaxBytes)] {
            XCTAssertNil(ConversationImageOriginalDocument(bytes))
        }
    }

    func testExportEligibilityRequiresExactOccurrenceAndActiveAncestry() throws {
        let path = "/fixture/\u{E9}/attachments/\(attachmentFilename)"
        let original = referenceRow(path: path)
        let image = try XCTUnwrap(ConversationImage.references(in: original, includesHostedImages: true).first)
        var child = Message(id: "child", role: .user, kind: .text, at: 2)
        child.parentId = original.id
        let sibling = Message(id: "sibling", role: .bot, kind: .text, at: 3)
        var state = CompanionState()
        state.messages["thread"] = [original, child, sibling]
        XCTAssertTrue(image.isCurrentOriginal(in: state, threadID: "thread", scope: .primary(activeLeafID: child.id)))
        for leaf in [nil, "missing", sibling.id] {
            XCTAssertFalse(image.isCurrentOriginal(in: state, threadID: "thread", scope: .primary(activeLeafID: leaf)))
        }

        let equivalentPath = "/fixture/e\u{301}/attachments/\(attachmentFilename)"
        XCTAssertEqual(equivalentPath, path)
        XCTAssertFalse(equivalentPath.utf8.elementsEqual(path.utf8))
        state.messages["thread"] = [referenceRow(path: equivalentPath), child]
        XCTAssertFalse(image.isCurrentOriginal(in: state, threadID: "thread", scope: .primary(activeLeafID: child.id)))

        var shifted = original
        shifted.text = ChatAttachments.composeMessage(text: "", attachments: [
            .init(kind: .image, path: equivalentPath), .init(kind: .image, path: path),
        ])
        state.messages["thread"] = [shifted, child]
        XCTAssertFalse(image.isCurrentOriginal(in: state, threadID: "thread", scope: .primary(activeLeafID: child.id)))

        state.messages["thread"] = [original, original, child]
        XCTAssertFalse(image.isCurrentOriginal(in: state, threadID: "thread", scope: .primary(activeLeafID: child.id)))
        XCTAssertFalse(image.isCurrentOriginal(in: state, threadID: "thread", scope: .roomOrRetained))
    }

    @MainActor
    func testTransferCannotPresentAnOriginalAfterLeavingItsBranch() async throws {
        let row = referenceRow(path: "/fixture/attachments/\(attachmentFilename)")
        let image = try XCTUnwrap(ConversationImage.references(in: row, includesHostedImages: true).first)
        let data = try XCTUnwrap(Data(base64Encoded: png))
        let sibling = Message(id: "sibling", role: .bot, kind: .text, at: 2)
        var state = CompanionState()
        state.messages["thread"] = [row, sibling]
        var activeLeaf = row.id
        var loaded = false
        var presented = false
        let transfer = ConversationAttachmentTransfer()

        let task = try XCTUnwrap(transfer.start {
            image.isCurrentOriginal(in: state, threadID: "thread", scope: .primary(activeLeafID: activeLeaf))
        } load: { _ in
            loaded = true
            activeLeaf = sibling.id
            return data
        } completion: { _ in
            presented = true
        })
        await task.value
        XCTAssertTrue(loaded)
        XCTAssertFalse(presented)
        XCTAssertEqual(transfer.phase, .idle)
    }
}
