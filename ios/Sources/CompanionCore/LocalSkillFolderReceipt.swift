#if os(macOS)
import Foundation

/// The local harness must explicitly confirm that the new skill is disabled.
struct LocalSkillFolderReceipt: Decodable {
    struct Installed: Decodable {
        let name: String
        let description: String
        let enabled: Bool
        let source: String
        let importedAt: String
        let warnings: [String]
        let skippedFiles: [String]
        let license: String?
        let compatibility: String?
        let uses: Int?
    }

    let installed: [Installed]
    let errors: [String]

    func verified(for path: String) -> SkillListing? {
        guard errors.isEmpty, installed.count == 1, let entry = installed.first,
              !entry.enabled, entry.source.utf8.elementsEqual(path.utf8),
              !entry.importedAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              entry.name.utf8.count <= 64,
              entry.name.wholeMatch(of: #/[a-z0-9]+(?:-[a-z0-9]+)*/#) != nil else { return nil }
        return SkillListing(
            name: entry.name, description: entry.description, enabled: false,
            source: entry.source, importedAt: entry.importedAt, license: entry.license,
            compatibility: entry.compatibility, warnings: entry.warnings,
            skippedFiles: entry.skippedFiles, uses: entry.uses
        )
    }

    static func folderPath(_ folder: URL) throws -> String {
        let path = folder.path
        guard folder.isFileURL, folder.baseURL == nil, (folder.host ?? "").isEmpty,
              folder.user == nil, folder.password == nil, folder.port == nil,
              folder.query == nil, folder.fragment == nil, path.hasPrefix("/"), path != "/",
              path.utf16.count <= 4096, !path.utf8.contains(0),
              !path.hasSuffix("\u{FEFF}"), path.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(path.utf8),
              !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }) else {
            throw APIError.transport("Choose a skill folder on this Mac.")
        }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink == false else {
            throw APIError.transport("Choose a folder directly on this Mac.")
        }
        return path
    }
}

extension CompanionClient {
    public func importLocalSkillFolder(botId: String, folder: URL) async throws -> SkillListing {
        guard canImportLocalSkillFolder, botId.utf8.count <= 128, BotOrganize.isMessageId(botId) else {
            throw APIError.transport("Select a bot on this Mac’s local harness.")
        }
        let path = try LocalSkillFolderReceipt.folderPath(folder)
        let body = try JSONEncoder().encode(["folder": path])
        let data = try await computerRoute("POST", "/api/bots/\(botId)/skills", body: body, expectedDirectStatus: 201)
        guard let receipt = try? JSONDecoder().decode(LocalSkillFolderReceipt.self, from: data),
              let installed = receipt.verified(for: path) else {
            throw APIError.transport("Couldn’t confirm the import.\u{00A0} Refresh the skill list before trying again.")
        }
        return installed
    }
}
#endif
