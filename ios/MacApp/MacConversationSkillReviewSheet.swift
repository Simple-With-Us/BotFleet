import AppKit
import CompanionCore
import SwiftUI

struct MacConversationSkillReviewSheet: View {
    @EnvironmentObject private var session: MacSession
    @State private var selected = Set<Data>()
    @State private var draft = ""
    @State private var showsDraft = false
    @State private var reviewTask: Task<Void, Never>?
    @State private var message: String?

    let review: MacConversationSkillReview

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review Conversation for Skills")
                .font(.title2)
            Text(sourceDescription)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if showsDraft {
                TextEditor(text: $draft)
                    .font(.body.monospaced())
                    .accessibilityLabel("Editable Skill Draft")
                    .frame(minHeight: 180)
            } else {
                switch review.source {
                case .local(let prompts), .paired(let prompts): promptSelection(prompts)
                }
            }

            if let message {
                Text(message)
                    .font(.callout)
            }

            HStack {
                Button(showsDraft ? "Done" : "Cancel", role: .cancel, action: session.dismissSkillReview)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                if reviewTask != nil {
                    ProgressView("Reviewing Recent Messages…")
                        .controlSize(.small)
                } else if showsDraft {
                    Button("Copy Draft", action: copyDraft)
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    startButton
                }
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private var sourceDescription: String {
        switch review.source {
        case .local:
            return "Choose from recent plain-text prompts to start an editable draft on This Mac.\u{00A0} Add the steps and checks yourself."
        case .paired:
            return "Choose the prompts to share with the connected server’s bot.\u{00A0} The server receives only the selected prompts and returns an editable draft."
        }
    }

    private func promptSelection(_ prompts: [MacConversationSkillReview.Prompt]) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if prompts.isEmpty {
                    Text("There are no recent plain-text prompts available for a draft.")
                        .foregroundStyle(.secondary)
                }
                ForEach(prompts) { prompt in
                    Toggle(isOn: Binding(
                        get: { selected.contains(prompt.id) },
                        set: { include in
                            if include { selected.insert(prompt.id) }
                            else { selected.remove(prompt.id) }
                        }
                    )) {
                        Text(verbatim: prompt.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 210)
    }

    @ViewBuilder private var startButton: some View {
        switch review.source {
        case .local(let prompts):
            Button("Prepare Draft") {
                guard session.isCurrentSkillReview(review),
                      let text = MacConversationSkillReview.localDraft(from: prompts, selecting: selected)
                else { return }
                draft = text
                showsDraft = true
            }
            .disabled(selected.isEmpty)
        case .paired:
            Button("Review on Server", action: startPairedReview)
                .disabled(selected.isEmpty || !session.canStartPairedSkillReview(review))
        }
    }

    private func startPairedReview() {
        guard reviewTask == nil, !selected.isEmpty, session.canStartPairedSkillReview(review) else { return }
        let prompts = selected
        message = nil
        // Keep the accepted request in flight if the sheet closes so opening
        // a new sheet cannot start a second request before this one settles.
        reviewTask = Task { @MainActor in
            defer { reviewTask = nil }
            do {
                let suggestion = try await session.reviewSkillsOnPairedHost(review, selecting: prompts)
                guard !Task.isCancelled, session.isCurrentSkillReview(review) else { return }
                switch suggestion {
                case .draft(let text):
                    draft = text
                    showsDraft = true
                case .insufficientContext:
                    message = "The recent messages did not establish a reusable skill."
                case .unavailable:
                    message = "The server did not return a readable skill draft."
                }
            } catch {
                guard !Task.isCancelled, session.isCurrentSkillReview(review) else { return }
                message = "The server could not review this conversation."
            }
        }
    }

    private func copyDraft() {
        guard session.isCurrentSkillReview(review) else { return }
        guard let text = MacConversationSkillReview.sanitizedSuggestion(draft) else {
            message = "Shorten the draft before copying it."
            return
        }
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(text, forType: .string) {
            draft = text
            message = "Draft copied."
        } else {
            message = "Could not copy the draft."
        }
    }
}
