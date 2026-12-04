import CompanionCore
import SwiftUI

struct MacTranscriptCardView: View {
    let card: OptionCard
    let threadId: String
    let messageId: String
    @EnvironmentObject private var session: MacSession
    @State private var answerText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(verbatim: card.title).fontWeight(.semibold)
            if !card.subtitle.isEmpty {
                Text(verbatim: card.subtitle).foregroundStyle(.secondary)
            }
            if let held = card.held, !held.isEmpty {
                Label { Text(verbatim: held) } icon: { Image(systemName: "exclamationmark.shield") }
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if card.dismissed == true {
                Text("Request Closed").font(.callout).foregroundStyle(.secondary)
            } else if let answer = card.answered {
                Label { Text(verbatim: answer) } icon: { Image(systemName: "checkmark") }
                    .font(.callout)
            } else if let target = session.transcriptCardTarget(threadId: threadId, messageId: messageId, card: card) {
                pendingActions(for: target)
            } else if !card.options.isEmpty {
                Text(verbatim: card.options.map { card.displayChoice(for: $0) }.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func pendingActions(for target: MacSession.TranscriptCardTarget) -> some View {
        let state = session.transcriptCardReplyState(for: target)
        let isSubmitting = state == .sending || state == .sent
        let choicesLayout = card.prefersStackedChoices
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 6))

        return VStack(alignment: .leading, spacing: 8) {
            if !card.options.isEmpty {
                choicesLayout {
                    ForEach(Array(card.options.enumerated()), id: \.offset) { _, choice in
                        Button {
                            submit(choice, to: target)
                        } label: {
                            Text(verbatim: card.displayChoice(for: choice))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .help(card.isPermission ? "Respond to this permission request" : "Send this answer")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(isSubmitting)
            }

            if !card.isPermission {
                HStack(spacing: 7) {
                    TextField("Type an Answer", text: $answerText)
                        .onSubmit { submitDraft(to: target) }
                        .frame(minWidth: 125, maxWidth: 260)
                    Button("Send Answer", systemImage: "arrow.up") { submitDraft(to: target) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.bordered)
                        .disabled(trimmedAnswer.isEmpty)
                        .help("Send your typed answer")
                }
                .disabled(isSubmitting)
            }

            if isSubmitting {
                ProgressView(state == .sending ? "Sending Answer…" : "Waiting for Conversation Update…")
                    .controlSize(.small)
            } else if state == .failed {
                Text("Couldn’t send the answer.\u{00A0} Try again.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var trimmedAnswer: String {
        answerText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func submitDraft(to target: MacSession.TranscriptCardTarget) {
        let text = trimmedAnswer
        guard !text.isEmpty else { return }
        submit(text, to: target, clearsDraft: true)
    }

    private func submit(_ choice: String, to target: MacSession.TranscriptCardTarget, clearsDraft: Bool = false) {
        Task {
            if await session.answerTranscriptCard(choice, for: target), clearsDraft {
                answerText = ""
            }
        }
    }
}
