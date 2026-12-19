import Foundation
import Testing
@testable import CompanionCore

struct SourceFileSelectionTests {
    private func fixtureDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    @Test func recognizesSourceExtensionsWithoutAcceptingPathsOrDotfiles() {
        for name in [
            "code-file.py", "code-file.ts", "code-file.tsx", "code-file.js", "code-file.jsx",
            "code-file.mjs", "code-file.cjs", "code-file.sql", "code-file.sh", "code-file.rb",
            "code-file.go", "code-file.rs", "code-file.java", "code-file.c", "code-file.h",
            "code-file.cpp", "code-file.hpp", "code-file.cs", "code-file.php", "code-file.swift",
            "code-file.kt", "code-file.yml", "code-file.yaml", "code-file.toml", "code-file.ini",
            "code-file.xml", "Main.SWIFT", ".config.ts",
        ] {
            #expect(ChatAttachments.isSourceFile(named: name))
        }

        for name in [
            ".swift", "folder/code-file.ts", "code-file\\file.ts", "code-file.ts/extra",
            "code-file.ts.exe", "code-file.é", "README", "page.html", "script.ps1", "icon.svg", "notes.txt",
        ] {
            #expect(!ChatAttachments.isSourceFile(named: name))
        }
    }

    @Test func sourceTextAndXmlDeclarationsStayPlainTextBeforeImageDetection() async throws {
        let base = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let fixtures: [(String, String)] = [
            ("source.swift", "<?xml version=\"1.0\"?><svg><text>let answer = 42</text></svg>"),
            ("document.xml", "<?xml version=\"1.0\"?><svg><text>plain source bytes</text></svg>"),
        ]
        for (name, value) in fixtures {
            let bytes = Data(value.utf8)
            let url = base.appendingPathComponent(name)
            try bytes.write(to: url)

            #expect(MacAttachmentRules.mime(forName: name, bytes: bytes) == "text/plain")
            let selected = try await MacSelectedAttachment.load(url)
            #expect(selected.mime == "text/plain")
            #expect(selected.data == bytes)
        }
    }

    @Test func sourceSelectionSavesGeneratedTextAttachmentUsableForDocumentFeedback() async throws {
        let base = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: base) }

        let originalName = "ReviewThis.swift"
        let bytes = Data("let answer = 42\n// preserve exact bytes\n".utf8)
        let selectedURL = base.appendingPathComponent(originalName)
        try bytes.write(to: selectedURL)
        let selected = try await MacSelectedAttachment.load(selectedURL)
        #expect(selected.mime == "text/plain")

        let directory = base.appendingPathComponent("attachments", isDirectory: true)
        let store = NativeMacChatAttachmentStore(directory: directory)
        let batch = try await store.save([selected])
        let path = try #require(batch.attachments.first?.path)
        #expect(path.hasSuffix(".txt"))

        let prompt = ChatAttachments.composeMessage(text: "Review this source", attachments: batch.attachments)
        let attachment = try #require(DocumentFeedbackAttachment.referenced(in: prompt).first)
        #expect(attachment.path == path)
        #expect(attachment.name == URL(fileURLWithPath: path).lastPathComponent)
        #expect(!prompt.contains(originalName))
        #expect(try DocumentFeedbackAttachment.decodeText(Data(contentsOf: URL(fileURLWithPath: path))).utf8.elementsEqual(bytes))
    }

    @Test func nonSourcePngRenamedWithAnUnknownExtensionRemainsAnImage() throws {
        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])
        #expect(!ChatAttachments.isSourceFile(named: "renamed.payload"))
        #expect(MacAttachmentRules.mime(forName: "renamed.payload", bytes: png) == "image/png")
    }
}
