import SwiftUI
import UniformTypeIdentifiers

/// A snapshot made on demand from a settled transcript row. The live
/// streaming bubble on each platform does not offer a reply action.
public struct ReplyMarkdownDocument: FileDocument, Sendable {
    public static let filename = "Bot Reply.md"
    public static var contentType: UTType { UTType(filenameExtension: "md") ?? .plainText }
    public static var readableContentTypes: [UTType] { [contentType] }
    let bytes: Data

    public init?(message: Message) {
        guard Self.canSave(message), let text = message.text else { return nil }
        bytes = Data(ChatAttachments.markdownWithAttachmentNames(text).utf8)
    }

    public static func canSave(_ message: Message) -> Bool {
        message.role == .bot && message.kind == .text && message.card == nil
            && message.queued != true && message.queueId != message.id
            && message.text?.unicodeScalars.contains(where: {
                !CharacterSet.whitespacesAndNewlines.contains($0)
            }) == true
    }

    public init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    public func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

public extension View {
    /// SwiftUI presents the system file picker directly from the in-memory
    /// document. Cancelling leaves no export file behind.
    func replyMarkdownExporter(document: Binding<ReplyMarkdownDocument?>) -> some View {
        modifier(ReplyMarkdownExporter(document: document))
    }
}

private struct ReplyMarkdownExporter: ViewModifier {
    @Binding var document: ReplyMarkdownDocument?
    @State private var presenting = false
    @State private var failed = false

    func body(content: Content) -> some View {
        content
            .fileExporter(isPresented: $presenting, document: document,
                          contentType: ReplyMarkdownDocument.contentType,
                          defaultFilename: ReplyMarkdownDocument.filename) { result in
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                    failed = true
                }
            }
            .onChange(of: document != nil) { _, available in presenting = available }
            .onChange(of: presenting) { _, visible in
                if !visible { document = nil }
            }
            .onDisappear {
                document = nil
                presenting = false
            }
            .alert("Couldn’t Save Markdown", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Choose a writable location and try again.")
            }
    }
}
