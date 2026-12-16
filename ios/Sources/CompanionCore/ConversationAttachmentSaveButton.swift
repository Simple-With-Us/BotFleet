import SwiftUI
import UniformTypeIdentifiers

/// The system file picker owns the destination. No transcript path is
/// opened locally and no downloaded content is executed or auto-previewed.
public struct ConversationAttachmentSaveButton: View {
    private struct Download: FileDocument {
        static var readableContentTypes: [UTType] { [.data] }
        static var writableContentTypes: [UTType] {
            [.data] + ConversationAttachment.contentTypes.keys.compactMap { UTType(filenameExtension: $0) }
        }
        let bytes: Data
        init(_ bytes: Data) { self.bytes = bytes }
        init(configuration: ReadConfiguration) throws {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: bytes)
        }
    }

    private let file: ConversationAttachment
    private let load: @MainActor () async throws -> Data
    @State private var document: Download?
    @State private var running: Task<Void, Never>?
    @State private var exporting = false
    @State private var failed = false

    public init(file: ConversationAttachment, load: @escaping @MainActor () async throws -> Data) {
        self.file = file
        self.load = load
    }

    public var body: some View {
        let type = UTType(filenameExtension: (file.filename as NSString).pathExtension) ?? .data
        Button {
            guard running == nil, !exporting else { return }
            running = Task { @MainActor in
                defer { if !Task.isCancelled { running = nil } }
                do {
                    let bytes = try await load()
                    try Task.checkCancellation()
                    document = Download(bytes)
                    exporting = true
                } catch {
                    if !Task.isCancelled { failed = true }
                }
            }
        } label: {
            if running == nil {
                Label("Save File", systemImage: "square.and.arrow.down")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading File")
            }
        }
        .disabled(running != nil || exporting)
        .accessibilityLabel("Save \(file.filename)")
        .fileExporter(isPresented: $exporting, document: document, contentType: type,
                      defaultFilename: file.filename) { result in
            document = nil
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled { failed = true }
        }
        .onChange(of: exporting) { _, visible in
            if !visible { document = nil }
        }
        .alert("Couldn’t Save File", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Make sure the original computer or server is connected and the file is still available.")
        }
        .onDisappear {
            running?.cancel()
            running = nil
            document = nil
            exporting = false
        }
    }
}
