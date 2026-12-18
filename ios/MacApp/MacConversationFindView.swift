import CompanionCore
import SwiftUI

struct MacConversationFindView: View {
    let target: MacSession.ComposerTarget
    let focusRequest: UUID?
    let inputFocus: FocusState<MacConversationInput?>.Binding
    var onClose: () -> Void

    @EnvironmentObject private var session: MacSession
    @State private var query = ""
    @State private var searchAttempt = 0
    @State private var searchResponse: SearchResponse?
    @State private var selectedMatch: MatchRequest?
    @State private var matchResponse: MatchResponse?

    private var request: SearchRequest {
        SearchRequest(query: query.trimmingCharacters(in: .whitespacesAndNewlines), attempt: searchAttempt)
    }

    private var hits: [SearchHit]? {
        guard searchResponse?.request == request else { return nil }
        return searchResponse?.hits
    }

    private var currentMatch: MatchRequest? {
        guard selectedMatch?.query == request.query else { return nil }
        return selectedMatch
    }

    var body: some View {
        let request = request
        let match = currentMatch

        VStack(spacing: 0) {
            searchBar
            Divider()
            if let match {
                matchContent(match)
            } else {
                searchContent
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
        .task(id: focusRequest) {
            await Task.yield()
            if !Task.isCancelled { inputFocus.wrappedValue = .find }
        }
        .onChange(of: request.query) { _, _ in
            selectedMatch = nil
            matchResponse = nil
        }
        .task(id: request) { await search(request) }
        .task(id: match) {
            if let match { await loadMatch(match) }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Search This Conversation", text: $query)
                .textFieldStyle(.plain)
                .focused(inputFocus, equals: .find)
                .onSubmit {
                    if let first = hits?.first, currentMatch == nil { open(first) }
                }
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") {
                    query = ""
                    inputFocus.wrappedValue = .find
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Clear the search text")
            }
            Button("Back To Conversation", action: onClose)
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .help("Close search and return to the conversation (Esc)")
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
        .frame(maxWidth: 804)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private var searchContent: some View {
        if request.query.count < 2 {
            notice("Enter at least two characters to search this conversation.")
        } else if request.query.utf8.count > 512 {
            notice("Shorten the search text and try again.")
        } else if searchResponse?.request != request {
            ProgressView("Searching…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let hits {
            if hits.isEmpty {
                notice("No matching messages.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Text(hits.count == 40 ? "Showing First 40 Results" : "\(hits.count) \(hits.count == 1 ? "Result" : "Results")")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.vertical, 10)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(hits) { hit in
                            Button { open(hit) } label: {
                                resultLabel(hit)
                            }
                            .buttonStyle(.plain)
                            .help("Show this message with the messages around it")
                            Divider()
                        }
                    }
                    .frame(maxWidth: 760)
                    .padding(.horizontal, 22)
                    .frame(maxWidth: .infinity)
                }
            }
        } else {
            VStack(spacing: 8) {
                Text("Couldn’t search this conversation.")
                Button("Try Again") { searchAttempt += 1 }
                    .help("Search this conversation again")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func resultLabel(_ hit: SearchHit) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(resultSender(hit)).fontWeight(.semibold).lineLimit(1)
                    if hit.at.isFinite, hit.at > 0 {
                        Text(Date(timeIntervalSince1970: hit.at / 1_000), format: .dateTime.month(.abbreviated).day().hour().minute())
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
                Text(highlightedSnippet(hit))
                    .font(.callout)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 6)
            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func resultSender(_ hit: SearchHit) -> String {
        switch hit.role {
        case .user: return "Your Message"
        case .system: return hit.from ?? "System"
        case .bot: return hit.from ?? session.activeTitle
        }
    }

    private func highlightedSnippet(_ hit: SearchHit) -> AttributedString {
        var snippet = AttributedString(hit.snippet)
        let length = hit.snippet.utf16.count
        guard hit.matchStart >= 0, hit.matchStart < length, hit.matchLength > 0,
              hit.matchLength <= length - hit.matchStart,
              let matched = Range(NSRange(location: hit.matchStart, length: hit.matchLength), in: hit.snippet),
              let start = AttributedString.Index(matched.lowerBound, within: snippet),
              let end = AttributedString.Index(matched.upperBound, within: snippet) else { return snippet }
        snippet[start..<end].inlinePresentationIntent = .stronglyEmphasized
        return snippet
    }

    @ViewBuilder
    private func matchContent(_ match: MatchRequest) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button("Back To Results", systemImage: "chevron.left") {
                    selectedMatch = nil
                    matchResponse = nil
                    inputFocus.wrappedValue = .find
                }
                .buttonStyle(.borderless)
                .help("Show the matching messages again")
                Spacer()
                Text("Message In Context")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 8)
            .frame(maxWidth: 804)
            .frame(maxWidth: .infinity)
            Divider()

            if matchResponse?.request != match {
                ProgressView("Loading Message…")
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let messages = matchResponse?.messages {
                MacConversationMatchContext(messages: messages, matchId: match.hit.messageId)
                    .id(match.id)
            } else {
                VStack(spacing: 8) {
                    Text(matchResponse?.messageMissing == true
                         ? "That message is no longer available."
                         : "Couldn’t load the messages around this match.")
                    if matchResponse?.messageMissing != true {
                        Button("Try Again") { open(match.hit) }
                            .help("Load the messages around this match again")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func open(_ hit: SearchHit) {
        guard hit.threadId == target.threadId else { return }
        selectedMatch = MatchRequest(query: request.query, hit: hit)
    }

    private func search(_ request: SearchRequest) async {
        guard request.query.count >= 2, request.query.utf8.count <= 512 else { return }
        do {
            try await Task.sleep(for: .milliseconds(200))
            let hits = try await session.findMessages(request.query, in: target)
            guard !Task.isCancelled, self.request == request else { return }
            searchResponse = SearchResponse(request: request, hits: hits)
        } catch {
            guard !Task.isCancelled, self.request == request else { return }
            searchResponse = SearchResponse(request: request, hits: nil)
        }
    }

    private func loadMatch(_ match: MatchRequest) async {
        do {
            let messages = try await session.findMessageContext(match.hit, in: target)
            guard !Task.isCancelled, currentMatch == match else { return }
            matchResponse = MatchResponse(request: match, messages: messages)
        } catch {
            guard !Task.isCancelled, currentMatch == match else { return }
            let missing = error as? MacSession.ConversationFindError == .missingMessage
            matchResponse = MatchResponse(request: match, messages: nil, messageMissing: missing)
        }
    }
}

enum MacConversationInput: Hashable {
    case composer
    case find
}

struct MacFindConversationCommands: Commands {
    @FocusedValue(\.findConversation) private var findConversation
    @FocusedValue(\.previousConversation) private var previousConversation
    @FocusedValue(\.nextConversation) private var nextConversation

    var body: some Commands {
        CommandGroup(before: .toolbar) {
            Button("Back") { previousConversation?() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(previousConversation == nil)
            Button("Forward") { nextConversation?() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(nextConversation == nil)
            Divider()
        }
        CommandGroup(after: .textEditing) {
            Button("Find In Conversation…") { findConversation?() }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(findConversation == nil)
                .help("Search the conversation shown in the window")
        }
    }
}

extension FocusedValues {
    @Entry var findConversation: (() -> Void)?
    @Entry var previousConversation: (() -> Void)?
    @Entry var nextConversation: (() -> Void)?
}

private struct SearchRequest: Hashable {
    var query: String
    var attempt: Int
}

private struct SearchResponse {
    var request: SearchRequest
    var hits: [SearchHit]?
}

private struct MatchRequest: Hashable {
    var query: String
    var hit: SearchHit
    let id = UUID()
}

private struct MatchResponse {
    var request: MatchRequest
    var messages: [Message]?
    var messageMissing = false
}
