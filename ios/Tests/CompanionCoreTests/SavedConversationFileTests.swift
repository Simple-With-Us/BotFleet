#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

final class SavedConversationFileTests: XCTestCase {
    private func fixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func writeFile(_ data: Data = Data("original bytes".utf8), at url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    func testCurrentRegularFileResolvesToItsOriginalURL() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("conversation.md")
        try writeFile(at: file)

        let saved = try XCTUnwrap(SavedConversationFile(exportedURL: file))
        XCTAssertEqual(saved.destination(isCurrent: true), file)
        XCTAssertNil(saved.destination(isCurrent: false))
    }

    func testRejectsDirectoryMissingFileAndUnsupportedURLs() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appendingPathComponent("missing.md")
        let nonFile = URL(string: "https://example.invalid/conversation.md")!
        let nonLocalFile = URL(string: "file://example.invalid/share/conversation.md")!

        XCTAssertNil(SavedConversationFile(exportedURL: directory))
        XCTAssertNil(SavedConversationFile(exportedURL: missing))
        XCTAssertNil(SavedConversationFile(exportedURL: nonFile))
        XCTAssertTrue(nonLocalFile.isFileURL)
        XCTAssertEqual(nonLocalFile.host, "example.invalid")
        XCTAssertNil(SavedConversationFile(exportedURL: nonLocalFile))
    }

    func testRejectsSymbolicLinkAndMultiplyLinkedRegularFile() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = directory.appendingPathComponent("original.md")
        let symbolicLink = directory.appendingPathComponent("symbolic.md")
        let hardLink = directory.appendingPathComponent("hard.md")
        try writeFile(at: original)
        try FileManager.default.createSymbolicLink(at: symbolicLink, withDestinationURL: original)
        try FileManager.default.linkItem(at: original, to: hardLink)

        XCTAssertNil(SavedConversationFile(exportedURL: symbolicLink))
        XCTAssertNil(SavedConversationFile(exportedURL: original))
        XCTAssertNil(SavedConversationFile(exportedURL: hardLink))
    }

    func testRejectsSameSizeFileReplacement() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("conversation.md")
        let displaced = directory.appendingPathComponent("displaced.md")
        let originalData = Data("original bytes".utf8)
        try writeFile(originalData, at: file)
        let saved = try XCTUnwrap(SavedConversationFile(exportedURL: file))

        try FileManager.default.moveItem(at: file, to: displaced)
        try writeFile(Data(repeating: 0x78, count: originalData.count), at: file)

        XCTAssertEqual(try Data(contentsOf: file).count, originalData.count)
        XCTAssertNil(saved.destination(isCurrent: true))
    }

    func testRejectsRemovedFile() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("conversation.md")
        try writeFile(at: file)
        let saved = try XCTUnwrap(SavedConversationFile(exportedURL: file))

        try FileManager.default.removeItem(at: file)

        XCTAssertNil(saved.destination(isCurrent: true))
    }

    func testRejectsInPlaceMutationEvenWhenSizeIsUnchanged() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("conversation.md")
        let originalData = Data("original bytes".utf8)
        try writeFile(originalData, at: file)
        let saved = try XCTUnwrap(SavedConversationFile(exportedURL: file))
        let originalDate = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        )

        try Data(repeating: 0x78, count: originalData.count).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: originalDate.addingTimeInterval(60)],
            ofItemAtPath: file.path
        )

        XCTAssertEqual(try Data(contentsOf: file).count, originalData.count)
        XCTAssertNil(saved.destination(isCurrent: true))
    }
}
#endif
