import CompanionCore
import SwiftUI

struct MacComposerCommandDiscovery: View {
    @EnvironmentObject private var session: MacSession
    @Binding var showsCommands: Bool
    @State private var target: MacSession.ComposerTarget?
    @State private var search = ""
    @State private var presentationID = UUID()

    let draft: String
    let onFind: () -> Void

    var body: some View {
        Group {
            if session.status.isConnected, let current = session.composerTarget {
                Button {
                    target = current
                    search = MacComposerCommand.searchSeed(from: draft)
                    presentationID = UUID()
                    showsCommands = true
                } label: {
                    Image(systemName: "command")
                        .frame(width: 20, height: 20)
                        .padding(4)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Conversation Commands")
                .help("Browse conversation commands")
                .popover(isPresented: $showsCommands, arrowEdge: .top) {
                    if let target {
                        MacComposerCommandPanel(target: target, search: search, onFind: onFind)
                            .id(presentationID)
                    }
                }
            }
        }
        .onChange(of: session.composerTarget?.commandScope) { _, _ in showsCommands = false }
        .onChange(of: session.status.isConnected) { _, connected in
            if !connected { showsCommands = false }
        }
    }
}

private struct MacComposerCommandPanel: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var search: String
    @State private var skills: [SkillListing] = []
    @State private var allowsNew = false
    @State private var skill: SkillListing?
    @State private var skillText: String?
    @State private var skillUnavailable = false
    @State private var showQuestion = false
    @State private var question = ""
    @State private var request: Request?
    @State private var error: String?

    let target: MacSession.ComposerTarget
    let onFind: () -> Void

    private struct Request {
        let id = UUID()
        let command: MacComposerCommand
        let question: String
    }

    init(target: MacSession.ComposerTarget, search: String, onFind: @escaping () -> Void) {
        self.target = target
        self.onFind = onFind
        _search = State(initialValue: search)
    }

    private var isCurrent: Bool {
        session.status.isConnected && session.composerTarget?.commandScope == target.commandScope
    }

    private var commands: [MacComposerCommand] {
        guard isCurrent else { return [] }
        return MacComposerCommand.available(
            canCreate: session.canCreateThreadOnActiveBot && allowsNew,
            canFind: session.canFindConversation,
            canAsk: session.canAskSideQuestion && !session.isAskingSideQuestion,
            canReview: session.canReviewConversationSkills && session.skillReview == nil
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let skill {
                skillDetail(skill)
            } else if showQuestion {
                questionForm
            } else {
                commandList
            }
            if let error {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            if request != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Running Command")
            }
        }
        .padding(12)
        .frame(width: 310)
        .task { await loadCapabilities() }
        .task(id: skill?.id) { await loadSkill() }
        .task(id: request?.id) {
            guard let request else { return }
            await run(request)
        }
        .onChange(of: isCurrent) { _, current in
            if !current { dismiss() }
        }
    }

    private var commandList: some View {
        let matches = commands.filter { $0.matches(search) }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let showsFleetSearch = session.canPresentFleetSearch
            && (query.isEmpty || "search fleet".contains(query) || "/search".contains(query))
        let skillQuery = query.hasPrefix("/") ? String(query.dropFirst()) : query
        let matchingSkills = skills.filter { skillQuery.isEmpty || $0.name.contains(skillQuery) }
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Search Commands", text: $search)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Search Commands")
            if matches.isEmpty && matchingSkills.isEmpty && !showsFleetSearch {
                Text("No Matching Commands").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(matches) { command in
                        Button { choose(command) } label: {
                            HStack {
                                Text(command.title)
                                Spacer()
                                Text(command.alias).monospaced().foregroundStyle(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if showsFleetSearch {
                        Button {
                            guard isCurrent, request == nil, session.canPresentFleetSearch else { return }
                            dismiss()
                            session.presentFleetSearch()
                        } label: {
                            HStack {
                                Text("Search Fleet…")
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                    if !matchingSkills.isEmpty {
                        Text("Enabled Skills").font(.caption.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        ForEach(matchingSkills) { entry in
                            Button {
                                guard isCurrent, request == nil else { return }
                                skillText = nil
                                skillUnavailable = false
                                skill = entry
                            } label: {
                                Label(entry.name, systemImage: "book")
                            }
                            .buttonStyle(.plain)
                            .help("Read the skill instructions")
                        }
                    }
                }
            }
            .frame(maxHeight: 230)
            .disabled(request != nil)
        }
    }

    private var questionForm: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Side Question").font(.headline)
            TextField("Question", text: $question, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...4)
            HStack {
                Button("Back", action: back).disabled(request != nil)
                Spacer()
                Button("Ask") {
                    guard isCurrent, request == nil, commands.contains(.sideQuestion) else { return }
                    let text = question.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    error = nil
                    request = Request(command: .sideQuestion, question: text)
                }
                .disabled(request != nil || !commands.contains(.sideQuestion)
                    || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func skillDetail(_ entry: SkillListing) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(entry.name).font(.headline)
            if let skillText {
                ScrollView {
                    Text(verbatim: skillText)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 240)
            } else if skillUnavailable {
                Text("Skill Instructions Unavailable").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Button("Back", action: back)
        }
    }

    private func back() {
        skill = nil
        showQuestion = false
        error = nil
    }

    private func choose(_ command: MacComposerCommand) {
        guard isCurrent, request == nil, commands.contains(command) else { return }
        error = nil
        switch command {
        case .find:
            dismiss()
            onFind()
        case .reviewSkills:
            dismiss()
            session.presentSkillReview(for: target)
        case .newConversation:
            request = Request(command: .newConversation, question: "")
        case .sideQuestion:
            showQuestion = true
        }
    }

    private func run(_ current: Request) async {
        guard !Task.isCancelled, isCurrent, request?.id == current.id,
              commands.contains(current.command) else {
            if request?.id == current.id { request = nil }
            return
        }
        let succeeded: Bool
        switch current.command {
        case .find, .reviewSkills:
            request = nil
            return
        case .newConversation:
            succeeded = await session.createThreadOnActiveBot()
        case .sideQuestion:
            succeeded = await session.askSideQuestion(current.question, to: target)
        }
        guard !Task.isCancelled, isCurrent, request?.id == current.id else { return }
        request = nil
        if succeeded {
            dismiss()
        } else {
            error = current.command == .sideQuestion ? "Could Not Ask the Side Question" : "Could Not Create Conversation"
        }
    }

    private var skillBotID: String? {
        guard case .bot(let id) = target.destination, !id.isEmpty,
              id.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
              }) else { return nil }
        return id
    }

    private func loadCapabilities() async {
        guard !Task.isCancelled, isCurrent, let botId = skillBotID else { return }
        guard let client = session.harnessClient else {
            let supported = await session.supportsNativeCommandThreadCreation(for: target)
            guard !Task.isCancelled, isCurrent else { return }
            allowsNew = supported
            return
        }
        async let config = client.config()
        async let skillList = client.botSkills(botId: botId)
        let projects = (try? await config)?.allowsMultipleBotThreads == true
        let response = try? await skillList
        guard !Task.isCancelled, isCurrent else { return }
        allowsNew = projects
        skills = response.map(MacComposerCommand.indexedSkills) ?? []
    }

    private func loadSkill() async {
        guard !Task.isCancelled, isCurrent, let skill, skills.contains(skill),
              let botId = skillBotID, let client = session.harnessClient else { return }
        let text = try? await client.skillText(botId: botId, name: skill.name)
        guard !Task.isCancelled, isCurrent, self.skill == skill else { return }
        if let text, text.utf8.count <= 256 * 1_024 {
            skillText = text
        } else {
            skillUnavailable = true
        }
    }
}

private extension MacSession.ComposerTarget {
    var commandScope: MacComposerCommandScope {
        switch destination {
        case .bot(let id):
            return .init(generation: generation, destination: .bot, ownerID: id, threadID: threadId)
        case .room(let id):
            return .init(generation: generation, destination: .room, ownerID: id, threadID: threadId)
        }
    }
}
