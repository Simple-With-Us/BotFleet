#if os(macOS)
import AppKit
#endif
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
    private let isCurrent: @MainActor () -> Bool
    private let load: @MainActor (ConversationAttachmentProgressHandler?) async throws -> Data
    @StateObject private var transfer = ConversationAttachmentTransfer()
    @State private var document: Download?
    @State private var failed = false
    #if os(macOS)
    @State private var exportedURL: URL?
    @State private var savedFile: SavedConversationFile?
    @State private var revealFailed = false
    #endif

    public init(
        file: ConversationAttachment,
        isCurrent: @escaping @MainActor () -> Bool,
        load: @escaping @MainActor (ConversationAttachmentProgressHandler?) async throws -> Data
    ) {
        self.file = file
        self.isCurrent = isCurrent
        self.load = load
    }

    public var body: some View {
        let type = UTType(filenameExtension: (file.filename as NSString).pathExtension) ?? .data
        // Check the whole branch only for a running save, not for every
        // idle file button on each transcript refresh.
        #if os(macOS)
        let showingDestination = exportedURL != nil
        #else
        let showingDestination = false
        #endif
        let current = (transfer.phase == .idle && document == nil && !showingDestination) || isCurrent()
        let presenting = Binding(
            get: { document != nil && current },
            set: { if !$0 { document = nil } }
        )
        VStack(alignment: .leading, spacing: 0) {
            if transfer.phase == .idle {
                Button(action: save) {
                    Label("Save File", systemImage: "square.and.arrow.down")
                }
                .disabled(document != nil)
                .accessibilityLabel("Save \(file.filename)")
                #if os(macOS)
                if current, let savedFile {
                    Button("Show in Finder", systemImage: "folder") {
                        reveal(savedFile)
                    }
                    .padding(.top, 4)
                    .accessibilityLabel("Show the saved copy of \(file.filename) in Finder")
                }
                #endif
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if case let .receiving(received, total) = transfer.phase {
                        ProgressView(value: Double(received), total: Double(total))
                            .progressViewStyle(.linear)
                            .accessibilityLabel("Downloading \(file.filename)")
                            .accessibilityValue(Text(counts(received, total)))
                        Text(counts(received, total))
                            .monospacedDigit()
                            .accessibilityHidden(true)
                    } else {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small).accessibilityHidden(true)
                            Text("Preparing File")
                        }
                    }
                    Button("Cancel", action: clear)
                        .accessibilityLabel("Cancel Saving \(file.filename)")
                }
                .frame(maxWidth: 260, alignment: .leading)
            }
        }
        .fileExporter(isPresented: presenting, document: document, contentType: type,
                      defaultFilename: file.filename) { result in
            document = nil
            guard isCurrent() else { return }
            #if os(macOS)
            if case .success(let url) = result { exportedURL = url }
            #endif
            if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                failed = true
            }
        }
        .alert("Couldn’t Save File", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Make sure the original computer or server is connected and the file is still available.")
        }
        #if os(macOS)
        .task(id: exportedURL) {
            guard let url = exportedURL else { return }
            let receipt = await Task.detached(priority: .utility) { SavedConversationFile(exportedURL: url) }.value
            guard !Task.isCancelled, exportedURL == url, isCurrent() else { return }
            savedFile = receipt
            if receipt == nil { exportedURL = nil }
        }
        .alert("Saved File Unavailable", isPresented: $revealFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The saved copy may have moved or changed.")
        }
        #endif
        .onChange(of: current) { _, valid in if !valid { clear() } }
        .onDisappear(perform: clear)
    }

    private func counts(_ received: Int, _ total: Int) -> String {
        let done = ByteCountFormatter.string(fromByteCount: Int64(received), countStyle: .file)
        let size = ByteCountFormatter.string(fromByteCount: Int64(total), countStyle: .file)
        return "\(done) of \(size)"
    }

    #if os(macOS)
    private func reveal(_ receipt: SavedConversationFile) {
        guard savedFile?.id == receipt.id, isCurrent() else { return }
        Task { @MainActor in
            let current = savedFile?.id == receipt.id && isCurrent()
            let destination = await Task.detached(priority: .userInitiated) {
                receipt.destination(isCurrent: current)
            }.value
            guard savedFile?.id == receipt.id, isCurrent() else { return }
            guard let destination else {
                savedFile = nil
                exportedURL = nil
                revealFailed = true
                return
            }
            NSWorkspace.shared.activateFileViewerSelecting([destination])
        }
    }
    #endif

    private func save() {
        guard document == nil else { return }
        guard isCurrent() else { failed = true; return }
        #if os(macOS)
        savedFile = nil
        exportedURL = nil
        #endif
        // Keep only the destination bindings while the loader is suspended.
        transfer.start(isCurrent: isCurrent, load: load) { [document = $document, failed = $failed] result in
            switch result {
            case .success(let bytes):
                document.wrappedValue = Download(bytes)
            case .failure:
                failed.wrappedValue = true
            }
        }
    }

    private func clear() {
        transfer.cancel()
        #if os(macOS)
        savedFile = nil
        exportedURL = nil
        revealFailed = false
        #endif
        document = nil
        failed = false
    }
}
