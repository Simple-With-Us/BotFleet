import SwiftUI
import CompanionCore

/// A bot's separate contexts. Tasks remain a compact sheet because they are
/// conversation navigation, not host configuration.
struct TaskManagerView: View {
    let bot: Bot
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var showingNewTask = false
    @State private var taskToRename: BotTask?
    @State private var title = ""
    @State private var archiveError: String?
    @State private var saving: Set<Session.TranscriptTarget> = []

    private var current: Bot { session.state.bot(bot.id) ?? bot }
    /// A snoozed thread SINKS rather than disappearing, and the one the
    /// person has open stays where it is — snoozing the conversation you are
    /// reading must not move it out from under the tap that snoozed it.
    private var conversations: PhoneThreadArchive {
        PhoneThreadArchive(bot: current, viewing: session.state.viewingThreadId(forBotId: current.id))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        BotAvatarWithProviderBadge(bot: current, size: 48, state: .idle, animated: false)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(current.name).font(.headline)
                            Text(current.title.isEmpty ? "Bot tasks" : current.title)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("A task is one conversation and result.\u{00A0} Routines continue the previous task on a schedule.")
                }

                Section("Tasks") {
                    ForEach(conversations.visible, id: \.threadId) { task in
                    let viewed = session.state.viewingThreadId(forBotId: current.id) == task.threadId
                    Button {
                        if task.archivedAt != nil {
                            readArchived(task)
                            return
                        }
                        Task {
                            // While the bot works, a non-active thread opens
                            // for reading only; switching stays gated on the
                            // turn finishing, as in the tab bar.
                            switch threadPickIntent(
                                busy: current.busy == true,
                                active: task.threadId == current.threadId,
                                viewing: session.state.viewingThreadId(forBotId: current.id) != nil,
                                canView: true
                            ) {
                            case .switchTo:
                                await session.switchTask(task, for: current)
                            case .view, .viewActive:
                                await session.viewThread(task, for: current)
                            case .none:
                                break
                            }
                            dismiss()
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(task.title.isEmpty ? "Untitled task" : task.title)
                                    .foregroundStyle(Color.primary)
                                    .opacity(task.isSnoozed() ? 0.6 : 1)
                                // The badge replaces the stamp while a thread
                                // sleeps: when it wakes is the more useful
                                // fact than when it started.
                                if task.archivedAt != nil {
                                    Label("Archived", systemImage: "archivebox")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if let snoozed = task.snoozeLabel() {
                                    Label(snoozed, systemImage: "moon.zzz")
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                } else {
                                    Text(RelativeStamp.list(task.createdAt) + (viewed ? " · Viewing" : ""))
                                        .font(.caption)
                                        .foregroundStyle(Color.secondary)
                                }
                            }
                            Spacer()
                            if task.threadId == current.threadId {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                            } else if viewed {
                                Image(systemName: "eye").foregroundStyle(Color.secondary)
                            }
                        }
                    }
                    .contextMenu {
                        archiveAction(task)
                        Button("Rename", systemImage: "pencil") {
                            title = task.title
                            taskToRename = task
                        }
                        // Sentence case: these are values in a menu, not
                        // headings.  Resolved on the TAP rather than when the
                        // menu was built, so a sheet left open overnight does
                        // not snooze until a morning already gone.
                        Menu {
                            Button("For 1 hour") { snooze(task, until: ThreadSnoozePreset.hour()) }
                            Button("Until tomorrow morning") {
                                snooze(task, until: ThreadSnoozePreset.tomorrowMorning())
                            }
                            Button("Until activity") { snooze(task, until: threadSnoozeUntilActivity) }
                        } label: {
                            Label("Snooze", systemImage: "moon.zzz")
                        }
                        if task.isSnoozed() {
                            Button("Stop snoozing", systemImage: "bell") { snooze(task, until: nil) }
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            Task { await session.deleteTask(task, for: current) }
                        } label: { Label("Delete", systemImage: "trash") }
                        .disabled((current.tasks?.count ?? 0) <= 1 || current.busy == true)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        archiveAction(task)
                    }
                    }
                }
                if !conversations.archived.isEmpty {
                    Section("Archived") {
                        ForEach(conversations.archived, id: \.threadId) { task in
                            HStack {
                                Button { readArchived(task) } label: {
                                    Label(task.title.isEmpty ? "Untitled task" : task.title, systemImage: "archivebox")
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                archiveAction(task)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
            }
            .navigationTitle("\(current.name)’s tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("New task", systemImage: "plus") {
                        title = ""
                        showingNewTask = true
                    }
                    .disabled(current.busy == true)
                }
            }
        }
        .alert("Could Not Update Conversation", isPresented: Binding(
            get: { archiveError != nil },
            set: { if !$0 { archiveError = nil } }
        )) {
            Button("OK") { archiveError = nil }
        } message: { Text(archiveError ?? "") }
        .alert("New task", isPresented: $showingNewTask) {
            TextField("Title (optional)", text: $title)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                Task {
                    await session.createTask(for: current, title: title.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
            }
        }
        .alert("Rename task", isPresented: Binding(
            get: { taskToRename != nil },
            set: { if !$0 { taskToRename = nil } }
        )) {
            TextField("Title", text: $title)
            Button("Cancel", role: .cancel) { taskToRename = nil }
            Button("Save") {
                guard let task = taskToRename else { return }
                Task { await session.renameTask(task, for: current, title: title) }
                taskToRename = nil
            }
        }
    }

    private func readArchived(_ task: BotTask) {
        let owner = current
        guard let target = session.transcriptTarget(for: .bot(owner), threadID: task.threadId) else { return }
        Task {
            guard session.isCurrentTranscript(target), let live = session.state.bot(owner.id) else { return }
            await session.viewThread(task, for: live)
            if session.isCurrentTranscript(target) { dismiss() }
        }
    }

    @ViewBuilder
    private func archiveAction(_ task: BotTask) -> some View {
        let owner = current
        if task.supportsThreadArchive == true,
           let target = session.transcriptTarget(for: .bot(owner), threadID: task.threadId) {
            let archive = task.archivedAt == nil
            Button(archive ? "Archive" : "Restore", systemImage: archive ? "archivebox" : "arrow.uturn.backward") {
                guard saving.insert(target).inserted else { return }
                Task {
                    defer { saving.remove(target) }
                    do {
                        try await session.setThreadArchived(archive, task: task, bot: owner, target: target)
                    } catch {
                        if session.isCurrentTranscript(target) { archiveError = error.localizedDescription }
                    }
                }
            }
            .disabled(saving.contains(target) || (archive && owner.busy == true && task.threadId == owner.threadId))
        }
    }

    /// Snooze one thread, or wake it with nil.  Only a bot thread can sleep:
    /// the bot-wide snooze is a wider thing and waking a thread never wakes
    /// the bot, because the person who stopped a bot did not ask for it back.
    private func snooze(_ task: BotTask, until snoozedUntil: Double?) {
        Task { await session.snoozeTask(task, for: current, snoozedUntil: snoozedUntil) }
    }
}

/// A channel's separate conversations: switch between them, rename or remove
/// one, and start a new one.  This is the desktop's channel task picker, with
/// the same limits — a bot-to-bot DM has exactly one conversation, a new task
/// needs a workspace that allows more than one, and nothing changes while the
/// channel is working or waiting on an answer, because the harness refuses it.
struct RoomTaskManagerView: View {
    let room: Room
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var showingNewTask = false
    @State private var taskToRename: BotTask?
    @State private var taskToDelete: BotTask?
    @State private var title = ""

    private var current: Room { session.state.rooms.first { $0.id == room.id } ?? room }
    private var tasks: [BotTask] { current.tasks ?? [] }
    private var blocked: Bool { session.state.roomTaskChangesBlocked(current) }
    private var canAddTask: Bool { session.config?.allowsMultipleBotThreads == true }
    private var roomWord: String { session.config?.roomTerminologyLabelLowered ?? "channel" }

    private var footerText: String {
        var text = "A task is one conversation in this \(roomWord).\u{00A0} Changes wait while a bot is working or needs an answer."
        if !canAddTask {
            text += "\u{00A0} To add another, switch Workspace Arrangement in Settings."
        }
        return text
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(current.name).font(.headline)
                        Text("\(current.memberIds.count) bots")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(footerText)
                }

                Section("Tasks") {
                    ForEach(tasks, id: \.threadId) { task in
                        taskRow(task)
                    }
                }
            }
            .navigationTitle("\(current.name) Tasks")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if canAddTask {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New Task", systemImage: "plus") {
                            title = ""
                            showingNewTask = true
                        }
                        .disabled(blocked)
                    }
                }
            }
        }
        .alert("New Task", isPresented: $showingNewTask) {
            TextField("Title (optional)", text: $title)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                Task {
                    await session.createRoomTask(for: current, title: title.trimmingCharacters(in: .whitespacesAndNewlines))
                    dismiss()
                }
            }
        }
        .alert("Rename Task", isPresented: Binding(
            get: { taskToRename != nil },
            set: { if !$0 { taskToRename = nil } }
        )) {
            TextField("Title", text: $title)
            Button("Cancel", role: .cancel) { taskToRename = nil }
            Button("Save") {
                guard let task = taskToRename else { return }
                let newTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
                taskToRename = nil
                guard !newTitle.isEmpty, newTitle != task.title else { return }
                Task { await session.renameRoomTask(task, for: current, title: newTitle) }
            }
        }
        .confirmationDialog(
            "Delete This Task?",
            isPresented: Binding(get: { taskToDelete != nil }, set: { if !$0 { taskToDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete Task", role: .destructive) {
                guard let task = taskToDelete else { return }
                taskToDelete = nil
                Task { await session.deleteRoomTask(task, for: current) }
            }
        } message: {
            Text("Its conversation is removed from this \(roomWord).\u{00A0} This can't be undone.")
        }
    }

    private func taskRow(_ task: BotTask) -> some View {
        Button {
            Task {
                await session.switchRoomTask(task, for: current)
                dismiss()
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title.isEmpty ? "Untitled task" : task.title)
                        .foregroundStyle(Color.primary)
                    Text(RelativeStamp.list(task.createdAt))
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                }
                Spacer()
                if task.threadId == current.threadId {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                }
            }
        }
        .disabled(blocked && task.threadId != current.threadId)
        .contextMenu {
            Button("Rename", systemImage: "pencil") {
                title = task.title
                taskToRename = task
            }
            .disabled(blocked)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                taskToDelete = task
            } label: { Label("Delete", systemImage: "trash") }
            .disabled(tasks.count <= 1 || blocked)
        }
    }
}
