import AppKit
import CompanionCore
import SwiftUI
import UniformTypeIdentifiers

struct MacImportBotsSheet: View {
    let target: MacSession.TeamImportTarget
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss

    private enum Source: Hashable { case playbook, project }
    private enum Draft {
        case playbook(fileName: String, body: Data, preview: MacTeamImport.Preview)
        case project(folder: String, scout: MacTeamImport.Scout)
    }

    @State private var source: Source = .playbook
    @State private var draft: Draft?
    @State private var pickerSource: Source = .playbook
    @State private var choosing = false
    @State private var folderPath = ""
    @State private var roomName = ""
    @State private var replace = false
    @State private var directory: [MacTeamImport.Candidate]?
    @State private var selectedCandidates = Set<String>()
    @State private var receipt: MacTeamImport.Receipt?
    @State private var remainingUndo: [MacTeamImport.UndoStep] = []
    @State private var missingRestores = 0
    @State private var keptChiefs = 0
    @State private var confirmUndo = false
    @State private var working = false
    @State private var importAttempted = false
    @State private var failure: String?

    private var canUseTarget: Bool { session.canUseTeamImportTarget(target) }
    private var hostName: String { target.route.endpointLabel(thisMacLabel: "This Mac") }
    private var fileTypes: [UTType] {
        pickerSource == .project ? [.folder] : [UTType(filenameExtension: "md") ?? .plainText, .json]
    }

    var body: some View {
        let canUndo = receipt != nil && session.teamImportUndoTarget(for: target) != nil
        VStack(alignment: .leading, spacing: 14) {
            Text("Import Bots").font(.title2.bold())
            Text("Destination: \(hostName)").foregroundStyle(.secondary)
            if receipt == nil ? !canUseTarget : !canUndo {
                Text("Return To The Original Host To Continue.").foregroundStyle(.secondary)
            }
            if let receipt {
                let undone = missingRestores > 0 || keptChiefs > 0 ? "Import Partly Undone" : "Import Undone"
                let count = receipt.bots.count
                Text(remainingUndo.isEmpty ? undone : "Imported \(count) \(count == 1 ? "Bot" : "Bots") Into \(hostName)")
                    .font(.headline)
                if missingRestores > 0 { Text("Archived Bots No Longer Present: \(missingRestores)") }
                if keptChiefs > 0 { Text("Newer Chief Of Staff Selections Kept: \(keptChiefs)") }
            } else {
                sourceControls.disabled(!canUseTarget || working || importAttempted)
                if let draft {
                    ScrollView {
                        preview(draft).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 320)
                    .disabled(!canUseTarget || working || importAttempted)
                }
            }
            if let failure { Text(failure).foregroundStyle(.red).font(.callout).textSelection(.enabled) }
            HStack {
                if working { ProgressView().controlSize(.small).accessibilityLabel("Working") }
                Spacer()
                Button(receipt == nil ? "Cancel" : "Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help(receipt == nil ? "Close the review without importing bots." : "Close the import summary.")
                    .disabled(working)
                if receipt != nil {
                    if !remainingUndo.isEmpty {
                        Button("Undo Import", role: .destructive) { confirmUndo = true }
                            .disabled(working || !canUndo)
                            .help(undoHelp(canUndo: canUndo))
                    }
                } else {
                    Button(replace && source == .playbook ? "Import And Archive Existing Bots" : "Import") {
                        importDraft()
                    }
                    .disabled(draft == nil || working || importAttempted || !canUseTarget)
                    .help(importHelp)
                }
            }
        }
        .padding(24)
        .frame(width: 510)
        .interactiveDismissDisabled(working)
        .fileImporter(isPresented: $choosing, allowedContentTypes: fileTypes) { result in
            pickedItem(result)
        }
        .confirmationDialog("Undo This Import?", isPresented: $confirmUndo, titleVisibility: .visible) {
            Button("Undo Import", role: .destructive) { undoImport() }
                .help("Remove the items created by the import and restore the archived bots.")
        } message: {
            Text("New Rooms And Their Conversations And New Routines Will Be Removed.\u{00A0} New Bots Will Be Archived, And Any Replaced Bots Will Be Restored.")
        }
    }

    private var sourceControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Source", selection: $source) {
                Text("Playbook File").tag(Source.playbook)
                Text("Project Folder").tag(Source.project)
            }
            .pickerStyle(.segmented)
            .help("Choose whether to review a playbook or build a team from a project folder.")
            .onChange(of: source) { _ in clearPreview() }
            if source == .playbook {
                Button("Choose Playbook…") { choose(.playbook) }
                    .help("Open a playbook file and review its bots and rooms before importing.")
            } else if target.route.isServer {
                TextField("Folder Path On This Server", text: $folderPath)
                    .onChange(of: folderPath) { _ in clearPreview() }
                Button("Scout Folder") { scout(folderPath.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .disabled(folderPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Scan the server folder and review a suggested team.")
            } else {
                Button("Choose Project Folder…") { choose(.project) }
                    .help("Select a project folder to scan for a suggested team.")
            }
        }
    }

    @ViewBuilder
    private func preview(_ draft: Draft) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch draft {
            case let .playbook(fileName, _, summary):
                Text(summary.name).font(.headline)
                Text(fileName).font(.caption).foregroundStyle(.secondary)
                if !summary.description.isEmpty { Text(summary.description) }
                ForEach(Array(summary.members.enumerated()), id: \.offset) { row in
                    member(row.element.name, title: row.element.title)
                }
                if let chief = summary.chiefOfStaff { Text("Chief Of Staff: \(chief)") }
                Text("Rooms: \(summary.rooms) · Playbooks: \(summary.playbooks) · Paused Routines: \(summary.routines)")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(Array(summary.apps.enumerated()), id: \.offset) { row in
                    Text(row.element.optional ? "Optional App: \(row.element.label)" : "Required App: \(row.element.label)")
                        .font(.callout)
                }
                Toggle("Archive Existing Bots", isOn: $replace)
                    .help("Archive the current bots on \(hostName) when importing the playbook.")
                if replace { Text("The Current Bots On \(hostName) Will Be Archived, Not Deleted.").font(.callout) }
            case let .project(folder, scout):
                Text(scout.profile.name).font(.headline)
                Text(folder).font(.caption).foregroundStyle(.secondary)
                TextField("New Room Name", text: $roomName)
                    .help("Name the room that will be created for the suggested team.")
                ForEach(scout.suggestion.manifest.team.members) { bot in
                    member(bot.name, title: bot.title)
                    if let reason = scout.suggestion.reasons?[bot.key] {
                        Text(reason).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let directory {
                    if directory.isEmpty { Text("No Matching Community Bots").font(.callout) }
                    ForEach(directory) { candidate in
                        Toggle(isOn: Binding(
                            get: { selectedCandidates.contains(candidate.slug) },
                            set: { selected in
                                if selected { selectedCandidates.insert(candidate.slug) }
                                else { selectedCandidates.remove(candidate.slug) }
                            }
                        )) { member(candidate.name, title: candidate.category) }
                        .help("Include \(candidate.name) in the imported team.")
                        Text(candidate.prompt).font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Button("Find Community Bots") {
                        perform { directory = try await target.client.teamImportCandidates(folder: folder) }
                    }
                    .help("Find optional community bots matched to this project.")
                }
            }
        }
    }

    private var importHelp: String {
        if !canUseTarget { return "Return to the original host to import this team." }
        if draft == nil { return "Choose a source and review the bots before importing." }
        if replace && source == .playbook {
            return "Import the reviewed playbook and archive the current bots on \(hostName)."
        }
        return "Import the reviewed team into \(hostName)."
    }

    private func undoHelp(canUndo: Bool) -> String {
        if !canUndo { return "Return to \(hostName) to undo this import." }
        if working { return "Wait for the current import action to finish." }
        return "Review what will be restored or removed before undoing this import."
    }

    private func member(_ name: String, title: String) -> some View {
        Text(verbatim: title.isEmpty ? name : "\(name) — \(title)")
    }

    private func clearPreview() {
        draft = nil
        directory = nil
        selectedCandidates.removeAll()
        replace = false
        failure = nil
    }

    private func choose(_ source: Source) {
        pickerSource = source
        choosing = true
    }

    private func pickedItem(_ result: Result<URL, any Error>) {
        guard canUseTarget, !working, !importAttempted else { return }
        switch result {
        case .failure(let error):
            failure = error.localizedDescription
        case .success(let url):
            if pickerSource == .project {
                // This picker is only shown for the loopback harness. A
                // remote folder is entered as a path on the remote host.
                scout(url.path)
            } else {
                clearPreview()
                perform {
                    let body = try Self.readPlaybook(url)
                    let summary = try await target.client.previewTeamImport(document: body)
                    draft = .playbook(fileName: url.lastPathComponent, body: body, preview: summary)
                }
            }
        }
    }

    private static func readPlaybook(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw MacTeamImport.InputError.notARegularFile
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let contents = try file.read(upToCount: MacTeamImport.maxBodyBytes + 1) ?? Data()
        return try MacTeamImport.fileBody(contents, extension: url.pathExtension)
    }

    private func scout(_ folder: String) {
        guard !folder.isEmpty, canUseTarget, !working, !importAttempted else { return }
        clearPreview()
        perform {
            let answer = try await target.client.scoutTeamImport(folder: folder)
            roomName = answer.suggestion.roomName
            draft = .project(folder: folder, scout: answer)
        }
    }

    private func importDraft() {
        guard let draft, !importAttempted else { return }
        perform {
            let document: Data
            let mode: MacTeamImport.Mode
            switch draft {
            case let .playbook(_, body, _):
                document = body
                mode = replace ? .replace : .add
            case let .project(folder, scout):
                document = try scout.document(adding: directory ?? [], selected: selectedCandidates)
                let room = roomName.trimmingCharacters(in: .whitespacesAndNewlines)
                mode = .project(folder: folder, room: room.isEmpty ? scout.suggestion.roomName : room)
            }
            importAttempted = true
            do {
                let imported = try await target.client.importTeam(document: document, mode: mode)
                receipt = imported
                remainingUndo = imported.undoSteps
            } catch {
                if MacTeamImport.canRetryImport(after: error) { importAttempted = false }
                throw error
            }
        }
    }

    private func undoImport() {
        guard let undoTarget = session.teamImportUndoTarget(for: target) else { return }
        perform(on: undoTarget) {
            while let step = remainingUndo.first {
                guard session.canUseTeamImportTarget(undoTarget) else { return }
                let bot = try await undoTarget.client.undoTeamImportStep(step)
                if case .restoreBot(_, let chief) = step {
                    if bot == nil { missingRestores += 1 }
                    else if chief && bot?.chiefOfStaff != true { keptChiefs += 1 }
                }
                session.applyTeamImportUndo(step, bot: bot, on: undoTarget)
                remainingUndo.removeFirst()
            }
        }
    }

    private func perform(
        on requestedTarget: MacSession.TeamImportTarget? = nil,
        _ action: @escaping @MainActor () async throws -> Void
    ) {
        let activeTarget = requestedTarget ?? target
        guard session.canUseTeamImportTarget(activeTarget), !working else { return }
        working = true
        failure = nil
        Task { @MainActor in
            defer { working = false }
            guard session.canUseTeamImportTarget(activeTarget) else { return }
            do { try await action() }
            catch {
                if importAttempted && receipt == nil {
                    failure = "The Import Did Not Return A Receipt.\u{00A0} Check The Destination Before Retrying.\u{00A0} \(error.localizedDescription)"
                } else {
                    failure = error.localizedDescription
                }
            }
        }
    }
}
