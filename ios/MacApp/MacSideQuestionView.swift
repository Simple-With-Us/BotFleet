import SwiftUI
import CompanionCore
#if os(macOS)
import AppKit
#endif

/// The side conversation beside the one on screen: the questions and the
/// answers the harness kept apart from the conversation itself.
public struct MacSideConversation: Equatable, Sendable {
    /// Names this side conversation in a follow-up and in a dismissal.
    public let sideId: String
    /// The bot whose conversation it was asked beside.
    public let botId: String
    /// The conversation it reads.
    public let threadId: String
    /// The questions and answers so far.
    public var turns: [SideTurn]

    public init(sideId: String, botId: String, threadId: String, turns: [SideTurn]) {
        self.sideId = sideId
        self.botId = botId
        self.threadId = threadId
        self.turns = turns
    }
}

struct MacSideQuestionView: View {
    @EnvironmentObject private var session: MacSession
    @State private var followUp: String = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            turns
            Divider()
            followUpBar
        }
        .frame(minWidth: 280, idealWidth: 340)
    }

    private var header: some View {
        HStack {
            Label("Side Question", systemImage: "bubble.left.and.bubble.right")
                .font(.headline)

            Spacer()

            Button("Dismiss") {
                Task { await session.dismissSideQuestion() }
            }
            .help("End this side question and close the drawer")
        }
        .padding(12)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var turns: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let conversation = session.sideConversation {
                    ForEach(Array(conversation.turns.enumerated()), id: \.offset) { _, turn in
                        MacSideQuestionTurn(turn: turn, botName: botName(for: conversation))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var followUpBar: some View {
        HStack(spacing: 8) {
            TextField("Ask a follow-up…", text: $followUp)
                .textFieldStyle(.roundedBorder)
                .onSubmit { ask() }
                .accessibilityLabel("Follow-Up Question")

            if session.isAskingSideQuestion {
                ProgressView()
                    .controlSize(.small)
                    .help("Waiting for the answer")
            } else {
                Button("Ask", action: ask)
                    .disabled(followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Ask this beside the conversation")
            }
        }
        .padding(12)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private func ask() {
        let question = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        Task {
            let asked = await session.askSideQuestionFollowUp(question)
            if asked { followUp = "" }
        }
    }

    private func botName(for conversation: MacSideConversation) -> String {
        session.state.bot(conversation.botId)?.name ?? "A bot"
    }
}

struct MacSideQuestionTurn: View {
    let turn: SideTurn
    let botName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(turn.role == .user ? "You" : botName)
                .font(.caption)
                .foregroundColor(.secondary)

            Text(turn.text)
                .font(.body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: turn.role == .user ? .trailing : .leading)
    }
}
