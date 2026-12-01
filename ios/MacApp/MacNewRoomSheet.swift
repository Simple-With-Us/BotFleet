import SwiftUI
import CompanionCore

/// File › New Room…: the phone's room sheet on the Mac (BF-2729).
///
/// A name, a folder, a bulletin, who responds first and the member bots go
/// to the harness as one request, so a refusal leaves no room behind.  The
/// rules of the form are `MacNewRoomForm`; this only draws them.
struct MacNewRoomSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var cwd = ""
    @State private var bulletin = ""
    @State private var responderKind = MacNewRoomForm.responderKinds[0]
    @State private var leadBotId = ""
    @State private var members = Set<String>()
    @State private var sending = false
    @State private var failure: String?

    private var bots: [Bot] { session.state.bots.filter { $0.hidden != true } }
    private var roster: [String] { bots.map(\.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Room").font(.headline)
            TextField("Name (optional)", text: $name)
                .autocorrectionDisabled()
            TextField("Working directory path on the host (optional)", text: $cwd)
                .autocorrectionDisabled()
            TextField("Bulletin (shared brief for the team)", text: $bulletin, axis: .vertical)
                .lineLimit(2...5)

            Divider()
            Text("Default Responder").font(.subheadline.weight(.semibold))
            Picker("Responds", selection: $responderKind) {
                Text("Everyone responds").tag("everyone")
                Text("Lead bot").tag("member")
                Text("Only when mentioned").tag("mentions")
            }
            .help("Choose how bots respond to messages in this room.")
            if responderKind == "member" {
                // Only members can be the lead, and the harness refuses the
                // mode without one, so there is no "none" to pick.
                Picker("Lead Bot", selection: $leadBotId) {
                    ForEach(bots.filter { members.contains($0.id) }) { bot in
                        Text(bot.name).tag(bot.id)
                    }
                }
                .help("Choose the room member that responds by default.")
            }

            Divider()
            Text("Bots").font(.subheadline.weight(.semibold))
            if bots.isEmpty {
                Text("No bot to add yet.\u{00A0} Add a bot first.").font(.caption).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(bots) { bot in
                            Toggle(isOn: membership(bot.id)) { Text(bot.name) }
                                .toggleStyle(.checkbox)
                                .help(members.contains(bot.id) ? "Leave this bot out of the room." : "Include this bot in the room.")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 200)
            }

            if let failure {
                Text(failure).foregroundStyle(.red).font(.caption).lineLimit(3)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close without creating a room")
                Button("Create") { create() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!MacNewRoomForm.canSubmit(memberCount: members.count, sending: sending))
                    .help(members.isEmpty ? "Select at least one bot first." : "Open a shared conversation with the selected bots.")
            }
        }
        .padding(24).frame(width: 460)
    }

    private func membership(_ botId: String) -> Binding<Bool> {
        Binding(
            get: { members.contains(botId) },
            set: { joined in
                if joined { members.insert(botId) } else { members.remove(botId) }
                leadBotId = MacNewRoomForm.leadBot(
                    toggling: botId, members: members, leadBotId: leadBotId, roster: roster
                )
            }
        )
    }

    private func create() {
        guard MacNewRoomForm.canSubmit(memberCount: members.count, sending: sending) else { return }
        sending = true
        failure = nil
        let form = MacNewRoomForm.submission(
            name: name, roster: roster, members: members, responderKind: responderKind,
            leadBotId: leadBotId, cwd: cwd, bulletin: bulletin
        )
        Task {
            defer { sending = false }
            do {
                try await session.createRoom(
                    name: form.name,
                    memberIds: form.memberIds,
                    cwd: form.cwd,
                    bulletin: form.bulletin,
                    defaultResponder: form.defaultResponder
                )
                // The session shows the new room as it makes it.
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}
