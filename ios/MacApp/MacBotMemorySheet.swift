import CompanionCore
import SwiftUI

struct MacBotMemorySheet: View {
    private static let maximumBytes = 256 * 1024

    let target: MacBotEditorTarget

    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: NativeBotMemorySnapshot?
    @State private var draft = ""
    @State private var previousDraft: String?
    @State private var topicRequest: TopicRequest?
    @State private var topicResult: TopicResult?
    @State private var operation: Operation?
    @State private var confirmation: Confirmation?
    @State private var failure: String?
    @State private var status: String?

    private struct TopicRequest: Equatable {
        let id = UUID()
        let topic: NativeBotMemoryTopic
    }

    private enum TopicResult {
        case loaded(String), failed
    }

    private enum Operation: Equatable {
        case reload, save
    }

    private enum Confirmation {
        case close, reload, restore

        var buttonTitle: String {
            switch self {
            case .close: return "Discard and Close"
            case .reload: return "Discard and Reload"
            case .restore: return "Replace Draft"
            }
        }

        var message: String {
            switch self {
            case .close: return "Closing will discard edits to MEMORY.md."
            case .reload: return "Reloading will discard edits to MEMORY.md if the reload succeeds."
            case .restore: return "Restoring the previous version will replace edits to your current draft."
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let snapshot {
                HStack(spacing: 0) {
                    sidebar(snapshot)
                        .frame(width: 176)
                    Divider()
                    document(snapshot)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                .frame(height: 340)
                .background(.background, in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(.quaternary)
                        .allowsHitTesting(false)
                }
            } else {
                Group {
                    if failure == nil {
                        ProgressView("Loading Memory…")
                    } else {
                        Label("Memory Unavailable", systemImage: "doc.text")
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 150)
            }

            if let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let status {
                Text(status)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            footer
        }
        .padding(20)
        .frame(width: 692)
        .interactiveDismissDisabled(isDirty || operation != nil)
        .alert("Discard Unsaved Edits?", isPresented: isConfirming, presenting: confirmation) { action in
            Button(action.buttonTitle, role: .destructive) { accept(action) }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        .task { await reload() }
        .task(id: topicRequest) { [request = topicRequest] in
            if let request { await loadTopic(request) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Bot Memory")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if let name = target.bot?.name {
                Text(verbatim: name)
                    .font(.headline)
            }
            Text("Memory files are notes in the bot’s local workspace.\u{00A0} BotFleet leaves prompts untouched.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func sidebar(_ snapshot: NativeBotMemorySnapshot) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                fileRow("MEMORY.md", icon: "doc.text", selected: topicRequest == nil) { select(nil) }
                Divider().padding(.vertical, 4)
                Text("Topics")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 8)
                ForEach(snapshot.topics) { topic in
                    fileRow(
                        topic.name,
                        icon: "doc.plaintext",
                        selected: topicRequest?.topic.id == topic.id
                    ) { select(topic) }
                }
                if snapshot.topics.isEmpty {
                    Text("No Topic Files")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                }
            }
            .padding(8)
        }
        .background(Color.secondary.opacity(0.06))
        .disabled(operation != nil)
    }

    private func fileRow(
        _ name: String,
        icon: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label {
                Text(verbatim: name)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: icon)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(selected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func document(_ snapshot: NativeBotMemorySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let topic = topicRequest?.topic
            HStack {
                Text(verbatim: topic?.name ?? "MEMORY.md")
                    .font(.headline.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if let topic {
                    Text("Read Only · \(topic.bytes.formatted()) Bytes")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("\(draftByteCount.formatted()) Bytes · 256 KiB Limit")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(draftByteCount > Self.maximumBytes ? Color.red : Color.secondary)
                }
            }
            .padding(12)
            Divider()
            if let topic {
                topicPreview(topic)
            } else {
                if !snapshot.exists && !isDirty {
                    Text("Start typing to create MEMORY.md.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .padding([.horizontal, .top], 12)
                }
                TextEditor(text: $draft)
                    .font(.body.monospaced())
                    .scrollContentBackground(.hidden)
                    .padding(7)
                    .accessibilityLabel("Editable MEMORY.md")
                    .disabled(operation != nil)
            }
        }
    }

    @ViewBuilder
    private func topicPreview(_ topic: NativeBotMemoryTopic) -> some View {
        switch topicResult {
        case .loaded(let text):
            if text.isEmpty {
                Text("This Topic Is Empty")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Text(verbatim: text)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
        case .failed:
            VStack(spacing: 8) {
                Label("Couldn’t Load Topic", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
                Button("Refresh Topics") {
                    Task { await refreshTopics() }
                }
                .disabled(operation != nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case nil:
            ProgressView("Loading Topic…")
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Reload", systemImage: "arrow.clockwise") { request(.reload) }
                .disabled(operation != nil)
                .help("Read the memory files again")
            if previousDraft != nil {
                Button("Undo Last Save") { request(.restore) }
                    .disabled(operation != nil)
                    .help("Put the previous text in the editor for you to review and save")
            }
            if operation != nil, snapshot != nil {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(operation == .save ? "Saving Memory" : "Reloading Memory")
            }
            Spacer()
            if isDirty {
                Text("Unsaved Edits")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Button("Close", role: .cancel) { request(.close) }
                .keyboardShortcut(.cancelAction)
                .disabled(operation != nil)
            Button("Save", action: save)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(operation != nil || !isDirty || draftByteCount > Self.maximumBytes)
        }
    }

    private var draftByteCount: Int { draft.utf8.count }

    private var isDirty: Bool {
        guard let snapshot else { return false }
        return !draft.utf8.elementsEqual(snapshot.text.utf8)
    }

    private var isConfirming: Binding<Bool> {
        Binding(
            get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }
        )
    }

    private func request(_ action: Confirmation) {
        guard operation == nil else { return }
        if isDirty {
            confirmation = action
        } else {
            accept(action)
        }
    }

    private func accept(_ action: Confirmation) {
        guard operation == nil else { return }
        confirmation = nil
        switch action {
        case .close:
            dismiss()
        case .reload:
            Task { await reload() }
        case .restore:
            guard let previousDraft else { return }
            draft = previousDraft
            select(nil)
            failure = nil
            status = "Previous text is in the editor.\u{00A0} Save to keep it."
        }
    }

    private func reload() async {
        guard operation == nil else { return }
        operation = .reload
        failure = nil
        status = nil
        defer { operation = nil }
        do {
            let loaded = try await session.readBotMemory(target)
            guard !Task.isCancelled else { return }
            adopt(loaded)
            previousDraft = nil
        } catch NativeBotMemoryError.tooManyTopics {
            guard !Task.isCancelled else { return }
            failure = "The memory folder has more than 1,024 topics."
        } catch NativeBotMemoryError.tooLarge {
            guard !Task.isCancelled else { return }
            failure = "MEMORY.md is larger than 256 KiB and can’t be opened here."
        } catch {
            guard !Task.isCancelled else { return }
            failure = "Couldn’t load memory."
        }
    }

    private func save() {
        guard let snapshot, operation == nil, isDirty, draftByteCount <= Self.maximumBytes else { return }
        let text = draft
        operation = .save
        failure = nil
        status = nil
        Task { @MainActor in
            defer { operation = nil }
            do {
                guard let saved = try await session.saveBotMemory(target, original: snapshot, text: text) else {
                    // The save committed to the original workspace after this editor lost its scope.
                    dismiss()
                    return
                }
                previousDraft = snapshot.text
                adopt(saved)
                status = "Memory Saved"
            } catch NativeBotMemoryError.changed {
                failure = "Memory changed since you opened it.\u{00A0} Your draft is still in the editor."
            } catch {
                failure = "Couldn’t save memory.\u{00A0} Your draft is still in the editor."
            }
        }
    }

    private func adopt(_ updated: NativeBotMemorySnapshot) {
        let selected = topicRequest?.topic.id
        snapshot = updated
        draft = updated.text
        select(updated.topics.first { $0.id == selected })
    }

    private func select(_ topic: NativeBotMemoryTopic?) {
        topicResult = nil
        topicRequest = topic.map { TopicRequest(topic: $0) }
    }

    private func refreshTopics() async {
        guard let original = snapshot, operation == nil else { return }
        operation = .reload
        failure = nil
        status = nil
        defer { operation = nil }
        do {
            let updated = try await session.readBotMemory(target)
            guard !Task.isCancelled else { return }
            snapshot = try original.refreshingTopics(from: updated)
            let selected = topicRequest?.topic.id
            select(updated.topics.first { $0.id == selected })
        } catch NativeBotMemoryError.tooManyTopics {
            guard !Task.isCancelled else { return }
            failure = "The memory folder has more than 1,024 topics."
        } catch NativeBotMemoryError.tooLarge {
            guard !Task.isCancelled else { return }
            failure = "MEMORY.md is larger than 256 KiB and can’t be opened here."
        } catch {
            guard !Task.isCancelled else { return }
            failure = "Couldn’t refresh the topics."
        }
    }

    private func loadTopic(_ request: TopicRequest) async {
        guard let snapshot, request == topicRequest, !Task.isCancelled else { return }
        do {
            let text = try await session.readBotMemoryTopic(target, snapshot: snapshot, topic: request.topic)
            guard request == topicRequest, !Task.isCancelled else { return }
            topicResult = .loaded(text)
        } catch {
            guard request == topicRequest, !Task.isCancelled else { return }
            topicResult = .failed
        }
    }
}
