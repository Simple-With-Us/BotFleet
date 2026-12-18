import AppKit
import CompanionCore
import SwiftUI

struct MacFleetSearchView: View {
    let presentation: MacSession.FleetSearchPresentation

    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var selection: Choice?
    @State private var response: SearchResponse?
    @State private var detail: DetailRequest?
    @State private var context: ContextState?
    @State private var missingChat = false

    private enum Choice: Hashable {
        case chat(SidebarSelection)
        case message(MacFleetSearchOrder.MessageKey)
    }

    private struct MessageResult: Identifiable {
        let hit: SearchHit
        var id: MacFleetSearchOrder.MessageKey { .init(hit) }
    }

    private struct SearchResponse {
        let term: String
        let hits: [SearchHit]?
    }

    private struct DetailRequest {
        let id = UUID()
        let hit: SearchHit
    }

    private enum ContextState {
        case loaded(MacSession.FleetSearchMatch)
        case unavailable
        case failed
    }

    private var target: MacSession.FleetSearchTarget { presentation.target }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var chats: [MacFleetSearchOrder.Chat] {
        session.namedFleetChats(matching: term, target: target)
    }

    private var hits: [MessageResult] {
        guard response?.term.utf8.elementsEqual(term.utf8) == true else { return [] }
        return (response?.hits ?? []).filter { session.ownsFleetSearchHit($0, target: target) }
            .map { MessageResult(hit: $0) }
    }

    private var choices: [Choice] {
        chats.map { .chat($0.id) } + hits.map { .message($0.id) }
    }

    private var openChoice: Choice? {
        MacFleetSearchOrder.selection(selection, in: choices)
    }

    private var searchText: Binding<String> {
        Binding(get: { query }, set: { value in
            let previousTerm = term
            query = value
            if !term.utf8.elementsEqual(previousTerm.utf8) {
                selection = nil
                response = nil
                missingChat = false
            }
        })
    }

    var body: some View {
        let currentTerm = term
        let request = detail

        VStack(spacing: 0) {
            if session.fleetSearchTarget == target {
                header
                Divider()
                if let request {
                    messageContext(request)
                } else {
                    results
                }
                Divider()
                footer
            }
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 410, idealHeight: 500)
        .focusedSceneValue(\.closeQuickSwitcher, presentation.isQuickSwitcher ? dismissQuickSwitcher : nil)
        .onChange(of: session.fleetSearchTarget) { _, current in
            if current != target { dismiss() }
        }
        .task(id: Data(currentTerm.utf8)) { await search(currentTerm) }
        .task(id: request?.id) {
            if let request { await loadContext(request) }
        }
    }

    private func dismissQuickSwitcher() {
        guard session.fleetSearchPresentation?.id == presentation.id else { return }
        dismiss()
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let detail {
                Button("Back to Results", systemImage: "chevron.left") { showResults() }
                    .labelStyle(.iconOnly)
                    .help("Back to Search Results")
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: detail.hit.name).font(.headline)
                    if let task = detail.hit.task {
                        Text(verbatim: task).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            } else {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                MacFleetSearchInput(text: searchText, onCommand: handleCommand)
            }
        }
        .padding(12)
    }

    private var footer: some View {
        HStack {
            if missingChat {
                Text("This Conversation Is No Longer Available")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(detail == nil ? nil : .cancelAction)
                .help("Close Fleet Search")
            if detail == nil {
                Button("Open") {
                    if let openChoice { open(openChoice) }
                }
                .disabled(openChoice == nil)
                .help("Open the Selected Search Result")
            } else if case .loaded(let match) = context, session.canOpenFleetSearchMatch(match, target: target) {
                Button("Open Conversation") {
                    if session.openFleetSearchMatch(match, target: target) {
                        dismiss()
                    } else {
                        missingChat = true
                    }
                }
                .keyboardShortcut(.defaultAction)
                .help("Open This Conversation at the Matching Message")
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var results: some View {
        let chats = self.chats
        let hits = self.hits
        let rows: [Choice] = chats.map { .chat($0.id) } + hits.map { .message($0.id) }
        if term.isEmpty && chats.isEmpty {
            notice("No Bots or Rooms to Open")
        } else if chats.isEmpty && hits.isEmpty {
            searchStatus
        } else {
            ScrollViewReader { proxy in
                List(selection: Binding(get: { MacFleetSearchOrder.selection(selection, in: rows) },
                                        set: { selection = $0 })) {
                    if !chats.isEmpty {
                        Section("Bots and Rooms") {
                            ForEach(chats) { chat in
                                let isRoom: Bool = if case .room = chat.id { true } else { false }
                                let choice = Choice.chat(chat.id)
                                Label(chat.name, systemImage: isRoom ? "person.3" : "bubble.left")
                                    .accessibilityHint(isRoom ? "Open Room" : "Open Bot")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                                    .tag(choice)
                                    .id(choice)
                                    .onTapGesture(count: 2) { open(choice) }
                            }
                        }
                    }
                    if !term.isEmpty {
                        Section("Messages") {
                            if hits.isEmpty {
                                searchStatus.frame(minHeight: 36)
                            } else {
                                ForEach(hits) { result in
                                    let choice = Choice.message(result.id)
                                    messageResult(result.hit)
                                        .tag(choice)
                                        .id(choice)
                                        .onTapGesture(count: 2) { open(choice) }
                                }
                            }
                        }
                    }
                }
                .onChange(of: MacFleetSearchOrder.selection(selection, in: rows), initial: true) { _, current in
                    if let current { proxy.scrollTo(current, anchor: .center) }
                }
                .onKeyPress(phases: [.down, .repeat]) { press in
                    guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
                    switch press.key {
                    case .upArrow: handleCommand(.previous)
                    case .downArrow: handleCommand(.next)
                    case .return: handleCommand(.open)
                    case .escape: handleCommand(.dismiss)
                    default: return .ignored
                    }
                    return .handled
                }
            }
        }
    }

    @ViewBuilder
    private var searchStatus: some View {
        if term.count < 2 {
            notice("Enter at Least Two Characters to Search Messages")
        } else if term.utf8.count > 512 {
            notice("Shorten the Search Text")
        } else if response?.term.utf8.elementsEqual(term.utf8) != true {
            ProgressView("Searching…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if response?.hits == nil {
            notice("Couldn’t Search Messages")
        } else if chats.isEmpty {
            notice("No Matches")
        } else {
            notice("No Matching Messages")
        }
    }

    private func messageResult(_ hit: SearchHit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: hit.name).fontWeight(.semibold)
                if let task = hit.task {
                    Text(verbatim: task).foregroundStyle(.secondary)
                }
                Spacer()
                if hit.at.isFinite, hit.at > 0 {
                    Text(Date(timeIntervalSince1970: hit.at / 1_000), format: .dateTime.month().day().hour().minute())
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            if !hit.onActivePath {
                Text("Saved Branch").font(.caption).foregroundStyle(.secondary)
            }
            Text(highlightedSnippet(hit)).lineLimit(3)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .help("Show This Message in Context")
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
    private func messageContext(_ request: DetailRequest) -> some View {
        switch context {
        case .loaded(let match) where session.ownsFleetSearchHit(request.hit, target: target):
            MacConversationMatchContext(messages: match.messages, matchId: request.hit.messageId, senderName: request.hit.name)
                .id(request.id)
        case .loaded, .unavailable:
            notice("This Message Is No Longer Available")
        case .failed:
            notice("Couldn’t Load This Message")
        case nil:
            ProgressView("Loading Message…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func notice(_ title: LocalizedStringKey) -> some View {
        Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open(_ choice: Choice) {
        guard detail == nil, session.fleetSearchTarget == target, choices.contains(choice) else { return }
        switch choice {
        case .chat(let id):
            if session.openFleetSearchChat(id, target: target) {
                dismiss()
            } else {
                missingChat = true
            }
        case .message(let id):
            guard let hit = hits.first(where: { $0.id == id })?.hit else { return }
            context = nil
            missingChat = false
            detail = DetailRequest(hit: hit)
        }
    }

    private func handleCommand(_ command: MacFleetSearchInput.Command) {
        guard detail == nil, session.fleetSearchTarget == target else { return }
        switch command {
        case .previous: selection = MacFleetSearchOrder.move(selection, in: choices, toward: .previous)
        case .next: selection = MacFleetSearchOrder.move(selection, in: choices, toward: .next)
        case .open:
            if let openChoice { open(openChoice) }
        case .dismiss: dismiss()
        }
    }

    private func showResults() {
        detail = nil
        context = nil
        missingChat = false
    }

    private func search(_ term: String) async {
        guard !Task.isCancelled, term.utf8.elementsEqual(self.term.utf8), session.fleetSearchTarget == target else { return }
        response = nil
        guard term.count >= 2, term.utf8.count <= 512 else { return }
        let hits: [SearchHit]?
        do {
            try await Task.sleep(for: .milliseconds(200))
            hits = try await session.searchFleetMessages(term, target: target)
        } catch {
            hits = nil
        }
        guard !Task.isCancelled, term.utf8.elementsEqual(self.term.utf8), session.fleetSearchTarget == target else { return }
        response = SearchResponse(term: term, hits: hits)
    }

    private func loadContext(_ request: DetailRequest) async {
        let result: ContextState
        do {
            result = .loaded(try await session.fleetSearchContext(request.hit, target: target))
        } catch MacSession.ConversationFindError.missingMessage {
            result = .unavailable
        } catch let error as APIError where error.isNotFound {
            result = .unavailable
        } catch {
            result = .failed
        }
        guard !Task.isCancelled, detail?.id == request.id, session.fleetSearchTarget == target else { return }
        context = result
    }
}

struct MacFleetSearchCommand: View {
    @FocusedValue(\.openQuickSwitcher) private var openQuickSwitcher
    @FocusedValue(\.closeQuickSwitcher) private var closeQuickSwitcher
    @FocusedValue(\.searchFleet) private var searchFleet

    var body: some View {
        Group {
            Button(closeQuickSwitcher == nil ? "Quick Switcher…" : "Close Quick Switcher") {
                perform(closeQuickSwitcher ?? openQuickSwitcher)
            }
            .keyboardShortcut("k", modifiers: [.command])
            .disabled(closeQuickSwitcher == nil && openQuickSwitcher == nil)
            .help("Switch to a Bot or Room, or Find a Message")
            Button("Search Fleet…") { perform(searchFleet) }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(searchFleet == nil)
                .help("Search Bot and Room Names and Messages Across This Fleet")
        }
    }

    private func perform(_ action: (() -> Void)?) {
        guard (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        action?()
    }
}

extension FocusedValues {
    @Entry var openQuickSwitcher: (() -> Void)?
    @Entry var closeQuickSwitcher: (() -> Void)?
    @Entry var searchFleet: (() -> Void)?
}

/// The AppKit field editor handles editing and input methods. Only plain
/// navigation commands from that editor move or open palette results.
private struct MacFleetSearchInput: NSViewRepresentable {
    enum Command { case previous, next, open, dismiss }
    @Binding var text: String
    let onCommand: (Command) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(input: self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = SearchField()
        field.placeholderString = "Search Bots, Rooms, and Messages"
        field.setAccessibilityLabel("Search Fleet")
        field.bezelStyle = .roundedBezel
        field.maximumNumberOfLines = 1
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.input = self
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            field.stringValue = text
        }
    }

    private final class SearchField: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var input: MacFleetSearchInput

        init(input: MacFleetSearchInput) { self.input = input }

        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField { input.text = field.stringValue }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if let event = NSApp.currentEvent,
               !event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty { return false }
            let command: Command
            switch selector {
            case #selector(NSResponder.moveUp(_:)): command = .previous
            case #selector(NSResponder.moveDown(_:)): command = .next
            case #selector(NSResponder.insertNewline(_:)): command = .open
            case #selector(NSResponder.cancelOperation(_:)): command = .dismiss
            default: return false
            }
            input.onCommand(command)
            return true
        }
    }
}
