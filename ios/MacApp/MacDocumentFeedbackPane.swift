import AppKit
import CompanionCore
import SwiftUI

struct MacDocumentFeedbackPane: View {
    let target: MacSession.DocumentFeedbackTarget
    let onClose: () -> Void

    @EnvironmentObject private var session: MacSession
    @State private var document: String?
    @State private var loadError: String?
    @State private var loadID = UUID()
    @State private var draft = DocumentFeedbackDraft()
    @State private var sendError: String?
    @State private var sendNotice: String?
    @State private var sendTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(target.attachment.name, systemImage: "doc.text")
                    .font(.headline)
                    .lineLimit(1)
                    .help(target.attachment.name)
                Spacer()
                Button("Close Document", systemImage: "xmark", action: onClose)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Close Document")
            }
            .padding(12)
            Divider()

            if let document {
                MacSelectableDocumentText(text: document, selection: $draft.selection)
                    .accessibilityLabel("Document Text")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                feedbackEditor(document)
            } else if let loadError {
                VStack(spacing: 10) {
                    Text(verbatim: loadError)
                        .multilineTextAlignment(.center)
                    Button("Retry") {
                        self.loadError = nil
                        loadID = UUID()
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView("Loading Document…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: loadID) { await loadDocument() }
        .onDisappear { sendTask?.cancel() }
    }

    private func feedbackEditor(_ text: String) -> some View {
        let canWrite = session.canSendDocumentFeedback(target)
        return VStack(alignment: .leading, spacing: 8) {
            if canWrite || !draft.note.isEmpty {
                Text("Select a passage and enter your feedback.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Feedback", text: $draft.note, axis: .vertical)
                    .lineLimit(2...5)
                    .disabled(sendTask != nil)
                Button("Send Feedback", systemImage: "paperplane") { sendFeedback(text) }
                    .disabled(!canWrite || sendTask != nil || draft.selection.length == 0
                        || draft.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !canWrite {
                Group {
                    if target.composer.address.host == .nativeThisMac {
                        Text("Select text to copy it into a reply.")
                    } else {
                        Text("Feedback is unavailable for this conversation.")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let sendError {
                Text(verbatim: sendError)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let sendNotice {
                Text(verbatim: sendNotice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
    }

    private func loadDocument() async {
        do {
            let text = try await session.readDocument(for: target)
            guard !Task.isCancelled, session.isDocumentFeedbackCurrent(target) else { return }
            document = text
        } catch {
            guard !Task.isCancelled, session.isDocumentFeedbackCurrent(target) else { return }
            loadError = error.localizedDescription
        }
    }

    private func sendFeedback(_ text: String) {
        guard sendTask == nil, session.canSendDocumentFeedback(target) else { return }
        sendError = nil
        sendNotice = nil
        do {
            let submission = try draft.prepare(attachment: target.attachment, text: text)
            sendTask = Task { @MainActor in
                defer { sendTask = nil }
                do {
                    let result = try await session.sendDocumentFeedback(submission, for: target)
                    guard !Task.isCancelled, session.isDocumentFeedbackCurrent(target) else { return }
                    draft = DocumentFeedbackDraft()
                    sendNotice = result.queued == true ? "Feedback Queued" : "Feedback Sent"
                } catch {
                    guard !Task.isCancelled, session.isDocumentFeedbackCurrent(target) else { return }
                    sendError = error.localizedDescription
                }
            }
        } catch {
            sendError = error.localizedDescription
        }
    }
}

/// SwiftUI's selectable Text does not report its selected range.  A plain
/// NSTextView supplies the UTF-16 offsets the comment contract takes.
private struct MacSelectableDocumentText: NSViewRepresentable {
    let text: String
    @Binding var selection: NSRange

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.importsGraphics = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.displaysLinkToolTips = false
        view.isContinuousSpellCheckingEnabled = false
        view.textContainerInset = NSSize(width: 8, height: 10)
        view.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textColor = .textColor
        view.backgroundColor = .textBackgroundColor
        view.string = text
        view.unregisterDraggedTypes()
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "")
        view.menu = menu
        let coordinator = context.coordinator
        coordinator.utf16Length = text.utf16.count
        if view.string.utf16.elementsEqual(text.utf16) { view.delegate = coordinator }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let coordinator = context.coordinator
        coordinator.selection = $selection
        coordinator.isUpdating = true
        defer { coordinator.isUpdating = false }
        let length = coordinator.utf16Length
        let range = selection.location >= 0 && selection.location <= length
            && selection.length >= 0 && selection.length <= length - selection.location
            ? selection : NSRange(location: 0, length: 0)
        if view.selectedRange() != range { view.setSelectedRange(range) }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var selection: Binding<NSRange>
        var isUpdating = false
        var utf16Length = 0

        init(selection: Binding<NSRange>) {
            self.selection = selection
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdating, let view = notification.object as? NSTextView else { return }
            selection.wrappedValue = view.selectedRange()
        }
    }
}
