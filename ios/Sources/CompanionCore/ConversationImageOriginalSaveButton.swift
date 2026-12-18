import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Bind the later download to the full bytes that produced this preview.
public struct ConversationImageOriginalPreview: Hashable, Sendable {
    public let image: ConversationImage
    private let digest: Data

    public init?(_ image: ConversationImage, data: Data) {
        guard case .attachment = image.id.origin, ConversationImageOriginalDocument(data) != nil else { return nil }
        self.image = image
        digest = Data(SHA256.hash(data: data))
    }

    func matches(_ data: Data) -> Bool {
        data.count <= ChatAttachments.imageMaxBytes && digest.elementsEqual(SHA256.hash(data: data))
    }
}

struct ConversationImageOriginalDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    static var writableContentTypes: [UTType] {
        ChatAttachments.displayImageMIME.compactMap { UTType(mimeType: $0, conformingTo: .image) }
    }

    let bytes: Data
    let contentType: UTType
    let filename: String

    init?(_ bytes: Data) {
        guard !bytes.isEmpty, bytes.count <= ChatAttachments.imageMaxBytes,
              let mime = ChatAttachments.sniffImageMIME(bytes), ChatAttachments.isDisplayImageMIME(mime),
              let type = UTType(mimeType: mime, conformingTo: .image),
              let fileExtension = type.preferredFilenameExtension,
              ChatAttachments.mime(forExtension: fileExtension) == mime,
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) as String? == type.identifier,
              CGImageSourceGetCount(source) > 0,
              CGImageSourceGetStatus(source) == .statusComplete,
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete else { return nil }
        self.bytes = bytes
        contentType = type
        filename = "Conversation Image.\(fileExtension)"
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.fileReadUnsupportedScheme)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

public struct ConversationImageOriginalSaveButton: View {
    private let preview: ConversationImageOriginalPreview
    private let isCurrent: @MainActor () -> Bool
    private let load: @MainActor () async -> Data?
    @StateObject private var transfer = ConversationAttachmentTransfer()
    @State private var attempt: UUID?
    @State private var document: ConversationImageOriginalDocument?
    @State private var failed = false

    public init(preview: ConversationImageOriginalPreview, isCurrent: @escaping @MainActor () -> Bool,
                load: @escaping @MainActor () async -> Data?) {
        self.preview = preview
        self.isCurrent = isCurrent
        self.load = load
    }

    public var body: some View {
        let current = isCurrent()
        let presentedAttempt = attempt
        let presenting = Binding(
            get: { presentedAttempt != nil && presentedAttempt == attempt && document != nil && isCurrent() },
            set: { if !$0, let presentedAttempt, presentedAttempt == attempt { document = nil } }
        )
        Group {
            if current {
                if transfer.phase == .idle {
                    Button("Save Original…", systemImage: "square.and.arrow.down", action: save)
                        .disabled(document != nil)
                } else {
                    ProgressView().controlSize(.small).accessibilityLabel("Preparing Original")
                }
            }
        }
        .fileExporter(isPresented: presenting, document: document, contentType: document?.contentType ?? .data,
                      defaultFilename: document?.filename) { result in
            guard let presentedAttempt, presentedAttempt == attempt, isCurrent() else { return }
            cancel()
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled { failed = true }
        }
        .alert("Couldn’t Save Original", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The original image could not be retrieved or saved.")
        }
        .onChange(of: current) { _, valid in if !valid { cancel() } }
        .onDisappear(perform: cancel)
    }

    private func save() {
        guard document == nil, transfer.phase == .idle, isCurrent() else { return }
        let id = UUID()
        attempt = id
        transfer.start(isCurrent: isCurrent) { _ in
            guard let data = await load(), !Task.isCancelled else { throw ConversationAttachmentError.unavailable }
            let matches = await Task.detached { [preview] in preview.matches(data) }.value
            guard matches, !Task.isCancelled else { throw ConversationAttachmentError.unavailable }
            return data
        } completion: { result in
            guard attempt == id else { return }
            document = (try? result.get()).flatMap(ConversationImageOriginalDocument.init)
            failed = document == nil
        }
    }

    private func cancel() {
        attempt = nil
        transfer.cancel()
        document = nil
        failed = false
    }
}
