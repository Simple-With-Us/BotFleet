import Foundation
import SwiftUI
import CompanionCore

/// Edits the bots in an existing room without changing its conversation history.
struct MacRoomMembersSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss

    let room: Room
    let route: UUID

    @State private var selectedIDs: [String]
    @State private var originalBots: [Bot]?
    @State private var saving = false
    @State private var failure: String?

    init(room: Room, route: UUID) {
        self.room = room
        self.route = route
        _selectedIDs = State(initialValue: Self.uniqueIDs(room.memberIds))
    }

    private var candidates: [Bot] {
        let eligible = session.roomMemberCandidates
        return (originalBots ?? []).filter { bot in
            eligible.contains {
                $0.id.utf8.elementsEqual(bot.id.utf8) && $0.threadId.utf8.elementsEqual(bot.threadId.utf8)
                    && $0.createdAt == bot.createdAt
            }
        }
    }
    private var candidateIDs: Set<Data> { Set(candidates.map { Data($0.id.utf8) }) }
    private var selectedKeys: Set<Data> { Set(selectedIDs.map { Data($0.utf8) }) }
    private var leadID: String? {
        ["member", "agent"].contains(room.defaultResponder.kind) ? room.defaultResponder.botId : nil
    }
    private var missingMembers: [String] {
        let eligible = candidateIDs
        return Self.uniqueIDs(room.memberIds + selectedIDs).filter { !eligible.contains(Data($0.utf8)) }
    }
    private var canEdit: Bool {
        originalBots != nil && !saving && session.archiveRoute == route && session.canEditRoomMembers(room)
    }
    private var canSave: Bool {
        canEdit && !selectedIDs.isEmpty && selectedKeys.isSubset(of: candidateIDs) &&
            selectedKeys != Set(room.memberIds.map { Data($0.utf8) }) &&
            (leadID.map { selectedKeys.contains(Data($0.utf8)) } ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Room Members")
                .font(.headline)
            Text(room.name)
                .foregroundStyle(.secondary)
                .lineLimit(2)

            Text("New members can see recent messages when they reply.\u{00A0} Removing a bot keeps its past replies in the Room.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if originalBots != nil && !saving && !canEdit {
                Text("This Room is busy or has changed.\u{00A0} Open Edit Members again when it’s idle.")
                    .foregroundStyle(.secondary)
            }
            if originalBots != nil && !missingMembers.isEmpty {
                Label {
                    Text("Remove unavailable bots before saving.\u{00A0} If the lead bot is unavailable, restore it first.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.callout)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)

                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(missingMembers, id: \.self) { memberID in
                            memberToggle(id: memberID, title: "Unavailable bot (\(memberID))", unavailable: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 100)
            }

            Divider()
            Text("Eligible Bots")
                .font(.subheadline.weight(.semibold))
            if originalBots == nil {
                ProgressView("Checking Available Bots…")
                    .controlSize(.small)
            } else if candidates.isEmpty {
                Text("No eligible bots are available.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(candidates) { bot in
                            memberToggle(id: bot.id, title: bot.name, unavailable: false)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 240)
            }

            if selectedIDs.isEmpty {
                Text("A room must have at least one member.")
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let leadID, !selectedKeys.contains(Data(leadID.utf8)) {
                Text("Keep the default responder bot as a room member.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .accessibilityLabel("Could not save room members: \(failure)")
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
                    .help(saveHelp)
            }
        }
        .padding(24)
        .frame(width: 460)
        .interactiveDismissDisabled(saving)
        .task(id: route) {
            guard originalBots == nil else { return }
            let bots = await session.availableRoomMembers(on: route)
            if !Task.isCancelled && route == session.archiveRoute { originalBots = bots }
        }
        .onChange(of: session.archiveRoute) { _, currentRoute in
            if currentRoute != route && !saving { dismiss() }
        }
    }

    private var saveHelp: String {
        if selectedIDs.isEmpty { return "Select at least one bot." }
        if let leadID, !selectedKeys.contains(Data(leadID.utf8)) {
            return "The default responder must remain a room member."
        }
        return "Save the room members."
    }

    private func memberToggle(id: String, title: String, unavailable: Bool) -> some View {
        let key = Data(id.utf8)
        let isLead = leadID.map { Data($0.utf8) == key } ?? false
        return Toggle(isOn: membership(id)) {
            HStack(spacing: 6) {
                Text(title)
                if isLead {
                    Text("Default Responder")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!canEdit || (isLead && selectedKeys.contains(key)))
        .help(isLead ? "The default responder must remain a room member." :
            (unavailable ? "Remove this unavailable bot from the room." :
                (selectedKeys.contains(key) ? "Remove this bot from the room." : "Add this bot to the room.")))
    }

    private func membership(_ id: String) -> Binding<Bool> {
        Binding(
            get: { selectedKeys.contains(Data(id.utf8)) },
            set: { joined in
                let key = Data(id.utf8)
                let current = selectedIDs.filter { Data($0.utf8) != key }
                if joined {
                    selectedIDs = orderedSelection(existing: current, adding: id)
                } else {
                    selectedIDs = current
                }
                failure = nil
            }
        )
    }

    private func orderedSelection(existing: [String], adding id: String) -> [String] {
        let existingKeys = Set(existing.map { Data($0.utf8) })
        let addedKey = Data(id.utf8)
        let newKeys = existingKeys.union([addedKey])
        let retainedOriginal = Self.uniqueIDs(room.memberIds).filter {
            newKeys.contains(Data($0.utf8))
        }
        let originalKeys = Set(room.memberIds.map { Data($0.utf8) })
        let additions = (originalBots ?? candidates).map(\.id).filter {
            let key = Data($0.utf8)
            return newKeys.contains(key) && !originalKeys.contains(key)
        }
        return Self.uniqueIDs(retainedOriginal + additions)
    }

    private func save() {
        guard canSave else { return }
        let generation = route
        let eligible = candidates
        let members = selectedIDs.compactMap { id in eligible.first { $0.id.utf8.elementsEqual(id.utf8) } }
        guard members.count == selectedIDs.count else { return }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await session.changeRoomMembers(room, members: members, on: generation)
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
