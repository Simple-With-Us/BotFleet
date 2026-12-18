import CompanionCore
import Foundation
import QuickLook
import SwiftUI

struct MacPDFPreviewButton: View {
    let file: ConversationAttachment
    let target: MacSession.ComposerTarget
    @EnvironmentObject private var session: MacSession
    @State private var request: Task<Void, Never>?
    @State private var preview: MacPDFPreviewFile?
    @State private var failed = false

    private var isCurrent: Bool { session.isCurrentConversationAttachment(file, for: target) }
    private var previewURL: Binding<URL?> {
        Binding(
            get: { isCurrent ? preview?.previewURL : nil },
            set: { if $0 == nil { preview = nil } }
        )
    }

    var body: some View {
        Button(action: open) {
            if request == nil {
                Label("Preview PDF", systemImage: "eye")
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Loading PDF")
            }
        }
        .buttonStyle(.borderless)
        .font(.footnote.weight(.semibold))
        .disabled(!isCurrent || request != nil || preview != nil)
        .quickLookPreview(previewURL)
        .alert("Couldn’t Preview PDF", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Make sure the original computer or server is connected and the attachment is a valid PDF.")
        }
        .onChange(of: isCurrent) { _, current in if !current { clear() } }
        .onDisappear(perform: clear)
    }

    private func open() {
        guard isCurrent, request == nil, preview == nil else { return }
        request = Task { @MainActor in
            defer { if !Task.isCancelled { request = nil } }
            do {
                let staged = try await MacPDFPreviewFile.prepare(file, isCurrent: { isCurrent }) {
                    try await session.downloadAttachment(file, for: target)
                }
                guard staged.previewURL != nil else { throw ConversationAttachmentError.unavailable }
                preview = staged
            } catch {
                if !Task.isCancelled, isCurrent { failed = true }
            }
        }
    }

    private func clear() {
        request?.cancel()
        request = nil
        preview = nil
        failed = false
    }
}
