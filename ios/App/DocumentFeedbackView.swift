import CompanionCore
import SwiftUI
import UIKit

struct DocumentFeedbackView: View {
    let target: Session.DocumentFeedbackTarget
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var document: String?
    @State private var draft = DocumentFeedbackDraft()
    @State private var loadAttempt = 0
    @State private var readError: String?
    @State private var sendError: String?
    @State private var sendTask: Task<Void, Never>?
    @State private var confirmingDiscard = false

    private var current: Bool { session.isCurrentDocumentFeedback(target) }
    private var canSend: Bool { session.canSendDocumentFeedback(in: target) }
    private var hasNote: Bool { !draft.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                if !current {
                    ContentUnavailableView(
                        "Attachment Unavailable", systemImage: "doc.badge.ellipsis",
                        description: Text("The connection or conversation changed.")
                    )
                } else if let document {
                    DocumentTextSelectionView(text: document, selection: $draft.selection)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if !canSend && !hasNote {
                        Text("This conversation cannot receive document feedback.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if let readError {
                    ContentUnavailableView {
                        Label("Couldn’t Open Document", systemImage: "doc.badge.ellipsis")
                    } description: {
                        Text(readError)
                    } actions: {
                        Button("Retry") { loadAttempt += 1 }
                    }
                } else {
                    ProgressView("Opening Document…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                if (current && document != nil && canSend) || hasNote {
                    feedbackComposer
                }
            }
            .padding()
            .navigationTitle(target.attachment.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        if hasNote { confirmingDiscard = true } else { dismiss() }
                    }
                    .disabled(sendTask != nil)
                }
            }
            .confirmationDialog("Discard this feedback?", isPresented: $confirmingDiscard, titleVisibility: .visible) {
                Button("Discard Feedback", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(hasNote || sendTask != nil)
        .task(id: loadAttempt) { await load() }
        .onChange(of: current) { _, isCurrent in
            if !isCurrent {
                document = nil
                draft.selection = NSRange(location: NSNotFound, length: 0)
                sendTask?.cancel()
                sendTask = nil
            } else {
                loadAttempt += 1
            }
        }
        .onDisappear { sendTask?.cancel() }
    }

    private var feedbackComposer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            if current, let document {
                if draft.selection.length > 0, let range = Range(draft.selection, in: document) {
                    Text(String(document[range]))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .accessibilityLabel("Selected Passage")
                        .accessibilityValue(String(document[range]))
                } else {
                    Text("Select a passage in the document to comment on it.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            TextField("Feedback", text: $draft.note, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...4)
                .disabled(sendTask != nil)
            if let sendError {
                Text(sendError)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Button(sendTask == nil ? "Send Feedback" : "Sending Feedback…", action: send)
                .buttonStyle(.borderedProminent)
                .disabled(!canSend || document == nil || draft.selection.length == 0 || !hasNote || sendTask != nil)
        }
    }

    private func load() async {
        guard current else { return }
        readError = nil
        do {
            let text = try await session.loadDocumentFeedbackText(in: target)
            guard !Task.isCancelled, current else { return }
            document = text
        } catch {
            guard !Task.isCancelled, current else { return }
            readError = error.localizedDescription
        }
    }

    private func send() {
        guard current, canSend, sendTask == nil, let document else { return }
        let submission: DocumentFeedbackDraft.Submission
        do {
            submission = try draft.prepare(attachment: target.attachment, text: document)
        } catch {
            sendError = error.localizedDescription
            return
        }
        sendError = nil
        sendTask = Task { @MainActor in
            defer { if !Task.isCancelled { sendTask = nil } }
            do {
                try await session.sendDocumentFeedback(submission, in: target)
                guard !Task.isCancelled, current else { return }
                draft = DocumentFeedbackDraft()
                dismiss()
            } catch {
                guard !Task.isCancelled, current else { return }
                sendError = error.localizedDescription
            }
        }
    }
}

private struct DocumentTextSelectionView: UIViewRepresentable {
    let text: String
    @Binding var selection: NSRange

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.dataDetectorTypes = []
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.text = text
        view.backgroundColor = .secondarySystemBackground
        view.layer.cornerRadius = 8
        view.accessibilityLabel = "Document Text"
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.selection = $selection
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var selection: Binding<NSRange>

        init(selection: Binding<NSRange>) {
            self.selection = selection
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            if textView.selectedRange.length > 0 {
                selection.wrappedValue = textView.selectedRange
            }
        }
    }
}
