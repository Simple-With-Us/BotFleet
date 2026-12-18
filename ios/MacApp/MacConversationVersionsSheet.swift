import CompanionCore
import SwiftUI

/// A snapshot for comparison.  It has no send, file, card or branch-switch action.
struct MacConversationVersionsSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        let target: MacComposerTarget
    }

    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var history: NativeConversationVersions?
    @State private var selection: Data?
    @State private var failure: String?
    let request: Request

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Conversation Versions").font(.title2.bold())
                    Text("Browsing imported history leaves your current conversation unchanged.")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if session.nativeVersionsTarget != request.target {
                Color.clear
            } else if let failure {
                ContentUnavailableView("Versions Unavailable", systemImage: "exclamationmark.triangle",
                                       description: Text(verbatim: failure))
            } else if let history {
                if history.versions.isEmpty {
                    ContentUnavailableView(
                        "No Alternate Versions", systemImage: "arrow.triangle.branch",
                        description: Text("This conversation has no other complete branches saved at import.")
                    )
                } else {
                    browser(history)
                }
            } else {
                ProgressView("Loading Conversation Versions…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 660, idealWidth: 820, minHeight: 420, idealHeight: 540)
        .task(id: request.id) {
            do {
                let loaded = try await session.importedVersions(for: request.target)
                selection = (loaded.versions.first(where: \.isSaved) ?? loaded.versions.first)?.id
                history = loaded
            } catch is CancellationError {
                if !Task.isCancelled { dismiss() }
            } catch NativeConversationTranscriptExport.ExportError.tooLarge {
                failure = "This conversation is too large to browse safely."
            } catch {
                failure = "The Mac couldn’t read the saved versions of this conversation."
            }
        }
    }

    private func browser(_ history: NativeConversationVersions) -> some View {
        HSplitView {
            List(selection: $selection) {
                ForEach(Array(history.versions.enumerated()), id: \.element.id) { index, version in
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Version \(index + 1)").font(.headline)
                        if version.isSaved {
                            Label("Saved at Import", systemImage: "bookmark.fill").font(.caption)
                        }
                        Text(verbatim: version.preview).lineLimit(3).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 5)
                    .tag(version.id)
                }
            }
            .frame(minWidth: 180, idealWidth: 230, maxWidth: 320)
            if let version = history.versions.first(where: { $0.id == selection }) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(history.messages(for: version)) { line in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(speaker(line.role)).font(.subheadline.bold()).foregroundStyle(.secondary)
                                Text(verbatim: line.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(20)
                }
                .id(version.id)
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Choose a Version", systemImage: "arrow.triangle.branch")
            }
        }
    }

    private func speaker(_ role: Message.Role) -> String {
        switch role {
        case .bot: "Bot"
        case .user: "You"
        case .system: "System"
        }
    }
}
