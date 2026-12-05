import CompanionCore
import SwiftUI

struct MacConversationMatchContext: View {
    let messages: [Message]
    let matchId: String

    @EnvironmentObject private var session: MacSession

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(messages) { message in
                        let isMatch = message.id == matchId
                        VStack(alignment: .leading, spacing: 6) {
                            if isMatch {
                                Label("Matched Message", systemImage: "magnifyingglass")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            row(message)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            isMatch ? Color.accentColor.opacity(0.11) : .clear,
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .id(message.id)
                    }
                }
                .frame(maxWidth: 760)
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
            .task(id: matchId) {
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(matchId, anchor: .center) }
            }
        }
    }

    @ViewBuilder
    private func row(_ message: Message) -> some View {
        switch message.kind {
        case .activity:
            // Search context keeps individual events addressable even when the
            // live conversation folds them into a single activity group.
            MacTranscriptActivityView(message: message)
        case .screen:
            Label("Screenshot", systemImage: "photo")
                .foregroundStyle(.secondary)
        default:
            VStack(alignment: .leading, spacing: 4) {
                let sender = message.from?.name ?? (message.role == .user ? "You" : session.activeTitle)
                Text(sender).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let card = message.card {
                    Text(card.title).font(.callout.weight(.semibold))
                    if !card.subtitle.isEmpty { Text(card.subtitle).font(.callout) }
                    if let answer = card.answered { Text(answer).font(.caption).foregroundStyle(.secondary) }
                }
                if let text = message.text, !text.isEmpty {
                    MarkdownText(renderedBlocks: session.transcriptEngine.renderedBlocks(for: message))
                        .textSelection(.enabled)
                }
            }
        }
    }
}
