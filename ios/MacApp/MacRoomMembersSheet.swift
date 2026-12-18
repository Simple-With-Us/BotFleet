import Foundation
import SwiftUI
import CompanionCore

/// Changes to the roster, lead and brief commit together or leave the Room intact.
struct MacRoomMembersSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    let room: Room
    let route: UUID

    @State private var selected: Set<Data>
    @State private var responder: GroupResponder
    @State private var bulletin: String
    @State private var originalBots: [Bot]?
    @State private var loadID = UUID()
    @State private var loadFailed = false
    @State private var saving = false
    @State private var failure: String?

    init(room: Room, route: UUID) {
        self.room = room
        self.route = route
        _selected = State(initialValue: Set(room.memberIds.map { Data($0.utf8) }))
        _responder = State(initialValue: room.defaultResponder)
        _bulletin = State(initialValue: room.bulletin)
    }

    /// Keep the identity seen when the editor opened, even if a bot is replaced.
    private var candidates: [Bot] {
        let eligible = Dictionary(grouping: session.roomMemberCandidates, by: { Data($0.id.utf8) })
        return (originalBots ?? []).filter { original in
            guard let matches = eligible[Data(original.id.utf8)], matches.count == 1, let bot = matches.first else {
                return false
            }
            return bot.threadId.utf8.elementsEqual(original.threadId.utf8) && bot.createdAt == original.createdAt
        }
    }

    private var canEdit: Bool {
        originalBots != nil && !saving && session.archiveRoute == route && session.canEditRoomMembers(room)
    }

    private var changed: Bool {
        selected != Set(room.memberIds.map { Data($0.utf8) }) || responder != room.defaultResponder
            || !bulletin.utf8.elementsEqual(room.bulletin.utf8)
    }

    private var leadKey: Data? {
        guard ["member", "agent"].contains(responder.kind), let id = responder.botId else { return nil }
        return Data(id.utf8)
    }

    private func validation(_ bots: [Bot]) -> String? {
        if selected.isEmpty { return "Select at least one bot." }
        let eligible = Set(bots.map { Data($0.id.utf8) })
        if let leadKey, !eligible.contains(leadKey) || !selected.contains(leadKey) {
            return "Choose a new lead or another responder setting before removing the unavailable lead."
        }
        if !selected.isSubset(of: eligible) { return "Remove unavailable bots before saving." }
        if bulletin.utf8.contains(0) { return "Remove the null character from the bulletin." }
        if bulletin.utf16.count > 12_000 { return "Keep the bulletin within 12,000 characters." }
        return nil
    }

    var body: some View {
        let bots = candidates
        let warning = validation(bots)
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Room").font(.headline)
            Text(room.name).foregroundStyle(.secondary).lineLimit(1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("New members can see recent messages when they reply.\u{00A0} Removing a bot keeps its past replies in the Room.")
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    members(bots)
                    Divider()
                    responderPicker(bots)
                    sharedBulletin
                }
                .disabled(!canEdit)
                .padding(.trailing, 4)
            }
            if loadFailed {
                HStack {
                    Text("No available bots could be loaded.").font(.callout)
                    Button("Try Again") {
                        loadFailed = false
                        loadID = UUID()
                    }
                }
            } else if let failure {
                Text(failure).font(.callout).foregroundStyle(.red)
            } else if originalBots != nil && !saving {
                if !canEdit {
                    Text("This Room is busy or has changed.\u{00A0} Open Edit Members again when it’s idle.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let warning {
                    Label(warning, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(saving)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canEdit || warning != nil || !changed)
            }
        }
        .padding(22)
        .frame(width: 480, height: 580)
        .interactiveDismissDisabled(saving)
        .task(id: loadID) {
            guard originalBots == nil else { return }
            let bots = await session.availableRoomMembers(on: route)
            guard !Task.isCancelled else { return }
            guard route == session.archiveRoute else { dismiss(); return }
            guard !bots.isEmpty else { loadFailed = true; return }
            originalBots = bots
        }
        .onChange(of: session.archiveRoute) { _, current in
            if current != route && !saving { dismiss() }
        }
    }

    @ViewBuilder
    private func members(_ bots: [Bot]) -> some View {
        let available = Set(bots.map { Data($0.id.utf8) })
        let missing = Self.uniqueIDs(room.memberIds + (originalBots ?? []).map(\.id)).filter {
            !available.contains(Data($0.utf8)) && selected.contains(Data($0.utf8))
        }
        Text("Members").font(.subheadline.weight(.semibold))
        if originalBots == nil {
            if !loadFailed { ProgressView("Checking Available Bots…").controlSize(.small) }
        } else {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(missing, id: \.self) { id in
                    memberToggle(id: id, title: "Unavailable bot (\(id))")
                }
                ForEach(bots) { bot in memberToggle(id: bot.id, title: bot.name) }
            }
        }
    }

    private func memberToggle(id: String, title: String) -> some View {
        let key = Data(id.utf8)
        let isLead = leadKey == key && selected.contains(key)
        let binding = Binding(get: { selected.contains(key) }, set: { joined in
            if joined { selected.insert(key) } else { selected.remove(key) }
            failure = nil
        })
        return Toggle(isOn: binding) {
            Text(verbatim: title).lineLimit(1)
            if isLead { Text("Lead").font(.caption).foregroundStyle(.secondary) }
        }
        .toggleStyle(.checkbox)
        .disabled(isLead)
        .help(isLead ? "Choose another responder before removing the lead." : "Include this bot in the Room.")
    }

    private func responderPicker(_ bots: [Bot]) -> some View {
        let choices = bots.filter { selected.contains(Data($0.id.utf8)) }
        let leadKind = room.defaultResponder.kind == "agent" ? "agent" : "member"
        return Picker("Default Responder", selection: $responder) {
            Text("Everyone Responds").tag(GroupResponder(kind: "everyone"))
            Text("Only When Mentioned").tag(GroupResponder(kind: "mentions"))
            if let leadKey, !choices.contains(where: { Data($0.id.utf8) == leadKey }) {
                Text("Unavailable Lead").tag(responder).disabled(true)
            }
            ForEach(choices) { bot in
                Text("Lead — \(bot.name)").tag(GroupResponder(kind: leadKind, botId: bot.id))
            }
        }
        .onChange(of: responder) { _, _ in failure = nil }
        .help("Choose who replies when a message has no explicit mention.")
    }

    private var sharedBulletin: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Shared Bulletin").font(.subheadline.weight(.semibold))
            Text("Each bot receives this brief every time it replies.")
                .font(.caption).foregroundStyle(.secondary)
            TextEditor(text: $bulletin)
                .font(.body).frame(height: 100)
                .accessibilityLabel("Shared Room Bulletin")
                .onChange(of: bulletin) { _, _ in failure = nil }
            Text("\(bulletin.utf16.count) / 12,000")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private func save() {
        let bots = candidates
        guard canEdit, changed else { return }
        if let warning = validation(bots) {
            failure = warning
            return
        }
        // Keep the existing speaking order and append additions in roster order.
        let order = Self.uniqueIDs(room.memberIds + bots.map(\.id)).filter { selected.contains(Data($0.utf8)) }
        let members = order.compactMap { id in bots.first { $0.id.utf8.elementsEqual(id.utf8) } }
        guard members.count == selected.count else {
            failure = "The available bots changed.\u{00A0} Check your selection and try again."
            return
        }
        let policy = responder
        let brief = bulletin
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await session.changeRoomMembers(room, members: members, responder: policy, bulletin: brief, on: route)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }

    private static func uniqueIDs(_ ids: [String]) -> [String] {
        var seen = Set<Data>()
        return ids.filter { seen.insert(Data($0.utf8)).inserted }
    }
}
