import CompanionCore
import SwiftUI
import UniformTypeIdentifiers

struct MacBotSkillsSheet: View {
    let target: MacBotEditorTarget

    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var response: SkillsResponse?
    @State private var skillTexts: [String: String] = [:]
    @State private var expandedSkill: String?
    @State private var isWorking = false
    @State private var failure: String?
    @State private var pickingFolder = false
    @State private var importedName: String?

    var body: some View {
        let unavailable = session.botSkillsUnavailableReason(for: target)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(target.bot.map { "Skills for \($0.name)" } ?? SkillsDisplay.title)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if unavailable == nil {
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await load() }
                    }
                    .disabled(isWorking)
                }
            }

            if let unavailable {
                Text(unavailable)
                    .foregroundStyle(.secondary)
            } else {
                if let response {
                    if session.canImportSkillFolder(for: target) {
                        Button("Import Skill Folder…", systemImage: "folder.badge.plus") {
                            pickingFolder = true
                        }
                        .disabled(isWorking || pickingFolder)
                        if let importedName {
                            Text("\(importedName) was imported and is off.\u{00A0} Open SKILL.md and review any warnings before enabling it.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    skillList(response)
                } else if failure == nil {
                    ProgressView("Loading Skills…")
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 530)
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder):
                Task { await importFolder(folder) }
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { failure = error.localizedDescription }
            }
        }
        .task {
            if session.botSkillsUnavailableReason(for: target) == nil { await load() }
        }
    }

    @ViewBuilder
    private func skillList(_ response: SkillsResponse) -> some View {
        let driverKind = session.modelInstances.first {
            $0.instanceId == target.bot?.modelSelection.instanceId
        }?.driverKind
        if let note = SkillsDisplay.engineNote(driverKind: driverKind) {
            Text(note).font(.callout).foregroundStyle(.secondary)
        }
        if let notice = SkillsDisplay.notIndexedNotice(response.notIndexed) {
            Label(notice, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.orange)
        }
        if response.skills.isEmpty {
            Text(session.canImportSkillFolder(for: target)
                 ? "Choose the folder containing SKILL.md.\u{00A0} Only Markdown files are imported."
                 : "This bot has no imported skills on its host.")
                .foregroundStyle(.secondary)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(response.skills) { skill in
                        row(skill)
                        Divider()
                    }
                }
            }
            .frame(height: 340)
        }
    }

    private func row(_ skill: SkillListing) -> some View {
        let view = SkillsDisplay.rowView(skill, opened: skillTexts[skill.name] != nil, busy: false)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(skill.name).font(.body.monospaced())
                    Text(skill.description).foregroundStyle(.secondary)
                }
                Spacer()
                Button(view.actionLabel) { Task { await toggle(skill) } }
                    .disabled(isWorking || view.actionDisabled)
            }
            Text(view.status).foregroundStyle(.secondary)
            if let usage = view.usage {
                Text(usage).foregroundStyle(.secondary)
            }
            if let gate = view.gateReason {
                Text(gate).foregroundStyle(.secondary)
            }
            if let heading = view.warningsHeading {
                Label(heading, systemImage: "exclamationmark.triangle").fontWeight(.semibold)
                ForEach(view.warnings, id: \.self) { warning in
                    Text(warning).foregroundStyle(.secondary)
                }
            }
            if let skipped = view.skippedNote {
                Text(skipped).foregroundStyle(.secondary)
            }
            Text(view.provenance).foregroundStyle(.secondary)
            Button(expandedSkill == skill.name ? SkillsDisplay.hideLabel : SkillsDisplay.openLabel) {
                Task { await openText(skill) }
            }
            .disabled(isWorking)
            if expandedSkill == skill.name, let text = skillTexts[skill.name] {
                Text(verbatim: text)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }
        .font(.callout)
        .padding(.vertical, 8)
    }

    private func importFolder(_ folder: URL) async {
        await perform {
            guard session.canImportSkillFolder(for: target), response != nil else {
                throw MacBotActionError.connectionChanged
            }
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            // Even a lost acknowledgement may have installed a new skill.
            // Never enable it based on text read before this attempt.
            skillTexts.removeAll()
            expandedSkill = nil
            let imported = try await session.importSkillFolder(folder, for: target)
            response?.skills.removeAll { $0.name == imported.name }
            response?.skills.insert(imported, at: 0)
            importedName = imported.name
        }
    }

    private func load() async {
        await perform {
            do {
                response = try await session.withBotSkills(for: target) { client, botId in
                    try await client.botSkills(botId: botId)
                }
                skillTexts.removeAll()
                expandedSkill = nil
            } catch let error as APIError where error.isNotFound || error.statusCode == 501 {
                response = nil
                throw MacBotActionError.skillsUnavailable
            }
        }
    }

    private func openText(_ skill: SkillListing) async {
        await perform {
            if expandedSkill == skill.name {
                expandedSkill = nil
                return
            }
            if skillTexts[skill.name] == nil {
                skillTexts[skill.name] = try await session.withBotSkills(for: target) { client, botId in
                    try await client.skillText(botId: botId, name: skill.name)
                }
            }
            expandedSkill = skill.name
        }
    }

    private func toggle(_ skill: SkillListing) async {
        guard skill.enabled || skillTexts[skill.name] != nil else { return }
        await perform {
            let updated = try await session.withBotSkills(for: target) { client, botId in
                try await client.setSkillEnabled(botId: botId, name: skill.name, enabled: !skill.enabled)
            }
            guard updated.name == skill.name else {
                throw APIError.transport("The host replied with a different skill.")
            }
            if let index = response?.skills.firstIndex(where: { $0.name == updated.name }) {
                response?.skills[index] = updated
            }
        }
    }

    private func perform(_ operation: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        failure = nil
        importedName = nil
        defer { isWorking = false }
        do {
            try await operation()
        } catch is CancellationError {
            return
        } catch {
            failure = error.localizedDescription
        }
    }
}
