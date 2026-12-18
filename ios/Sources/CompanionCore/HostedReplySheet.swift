import SwiftUI

/// A separate draft keeps attachments, voice input and existing text in the
/// main composer intact. No automatic retry after an uncertain delivery.
public struct HostedReplySheet: View {
    private let target: HostedMessageReply
    private let send: @MainActor (String, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft = ""
    @State private var sending = false
    @State private var warning: String?
    @State private var attempt: Attempt?
    @State private var needsSelection = false

    private struct Attempt {
        let id = UUID().uuidString
        let text: String
        // Leave a margin inside the host's ten-minute receipt window.
        let expires = ContinuousClock.now.advanced(by: .seconds(480))
    }

    public init(target: HostedMessageReply, send: @escaping @MainActor (String, String) async throws -> Void) {
        self.target = target
        self.send = send
    }

    public var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Label("Replying To", systemImage: "arrowshape.turn.up.left")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: target.preview)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Divider()
                if let attempt {
                    ScrollView {
                        Text(verbatim: attempt.text)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                } else {
                    TextEditor(text: $draft)
                        .accessibilityLabel("Your Reply")
                        .font(.body)
                        .focused($focused)
                        .frame(minHeight: 88)
                }
                if let warning {
                    Text(warning).font(.callout).foregroundStyle(.secondary)
                } else if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          ScopedConversationActions.editedText(draft) == nil {
                    Text("Use plain text without attachment tags, up to 64 KB.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding()
            .navigationTitle("Reply to Message")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(attempt == nil ? "Cancel" : "Close") { dismiss() }
                        .disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(attempt == nil ? "Send Reply" : "Retry") {
                        submit()
                    }
                    .disabled(sending || needsSelection || ScopedConversationActions.editedText(draft) == nil)
                }
            }
        }
        .interactiveDismissDisabled(sending || !draft.isEmpty)
        .onAppear { focused = true }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 500, minHeight: 330, idealHeight: 400)
        #endif
    }

    private func submit() {
        guard !sending, !needsSelection, let text = ScopedConversationActions.editedText(draft) else { return }
        let current = attempt ?? Attempt(text: text)
        guard ContinuousClock.now < current.expires else {
            needsSelection = true
            warning = "Retry expired.\u{00A0} Check the conversation before sending again."
            return
        }
        attempt = current
        sending = true
        warning = nil
        Task { @MainActor in
            defer { sending = false }
            do {
                try await send(current.text, current.id)
                dismiss()
            } catch APIError.status(429, _) {
                warning = "The conversation is busy.\u{00A0} Wait a moment, then retry."
            } catch APIError.status(let code, _) where HostedMessageReply.needsNewSelection(after: code) {
                needsSelection = true
                warning = "This selection is no longer available.\u{00A0} Copy your reply and select the message again."
            } catch {
                warning = "Delivery is unconfirmed.\u{00A0} Check the conversation before retrying."
            }
        }
    }
}
