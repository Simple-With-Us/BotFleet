import CompanionCore
import SwiftUI

struct MacConversationMatchContext: View {
    let messages: [Message]
    let matchId: String
    var senderName: String? = nil
    var highlightsPin = false

    @EnvironmentObject private var session: MacSession
    @AccessibilityFocusState private var isMatchFocused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(messages, id: \.matchContextIdentity) { message in
                        let isMatch = message.id.utf8.elementsEqual(matchId.utf8)
                        VStack(alignment: .leading, spacing: 6) {
                            if isMatch {
                                Label(highlightsPin ? "Pinned Message" : "Matched Message",
                                      systemImage: highlightsPin ? "pin.fill" : "magnifyingglass")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tint)
                                    .accessibilityAddTraits(.isHeader)
                                    .accessibilityFocused($isMatchFocused)
                            }
                            row(message)
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            isMatch ? Color.accentColor.opacity(0.11) : .clear,
                            in: RoundedRectangle(cornerRadius: 10)
                        )
                        .id(message.matchContextIdentity)
                    }
                }
                .frame(maxWidth: 760)
                .padding(.horizontal, 22)
                .padding(.vertical, 14)
                .frame(maxWidth: .infinity)
            }
            .task(id: Data(matchId.utf8)) {
                await Task.yield()
                if !Task.isCancelled {
                    proxy.scrollTo(Data(matchId.utf8), anchor: .center)
                    isMatchFocused = true
                }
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
                let sender = message.from?.name ?? fallbackSender(for: message)
                Text(sender).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if let card = message.card {
                    Text(card.title).font(.callout.weight(.semibold))
                    if !card.subtitle.isEmpty { Text(card.subtitle).font(.callout) }
                    if let answer = card.answered { Text(answer).font(.caption).foregroundStyle(.secondary) }
                }
                if let text = message.text, !text.isEmpty {
                    if highlightsPin {
                        let display = ChatAttachments.split(text).display
                        if display.isEmpty {
                            Label("Attachment", systemImage: "paperclip")
                                .foregroundStyle(.secondary)
                        } else {
                            MarkdownText(renderedBlocks: session.transcriptEngine.renderedBlocks(for: message, text: display))
                                .textSelection(.enabled)
                        }
                    } else {
                        MarkdownText(renderedBlocks: session.transcriptEngine.renderedBlocks(for: message))
                            .textSelection(.enabled)
                    }
                }
            }
        }
    }

    private func fallbackSender(for message: Message) -> String {
        switch message.role {
        case .user: return "You"
        case .system: return "System"
        case .bot: return senderName ?? session.activeTitle
        }
    }
}

private extension Message {
    var matchContextIdentity: Data { Data(id.utf8) }
}
