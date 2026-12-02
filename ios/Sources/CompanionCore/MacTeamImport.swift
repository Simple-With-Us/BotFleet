#if os(macOS)
import Foundation

/// Only the Mac window uses the team routes. The phone deliberately cannot
/// preview, scout, or import a team through its paired-device connection.
public enum MacTeamImport {
    // The harness caps the JSON body, not just the original file.
    public static let maxBodyBytes = 1_000_000

    public enum InputError: LocalizedError, Sendable {
        case fileTooLarge, invalidText, invalidJSON, notARegularFile

        public var errorDescription: String? {
            switch self {
            case .fileTooLarge: return "The Team File Is Too Large."
            case .invalidText: return "The Playbook Must Be UTF-8 Text."
            case .invalidJSON: return "The Team File Must Contain A JSON Object."
            case .notARegularFile: return "Choose A Regular Playbook Or Team File."
            }
        }
    }

    public static func fileBody(_ file: Data, extension fileExtension: String) throws -> Data {
        guard file.count <= maxBodyBytes else { throw InputError.fileTooLarge }
        guard let text = String(data: file, encoding: .utf8) else { throw InputError.invalidText }
        if ["md", "markdown"].contains(fileExtension.lowercased()) {
            let body = try JSONEncoder().encode(text)
            guard body.count <= maxBodyBytes else { throw InputError.fileTooLarge }
            return body
        }
        guard (try? JSONSerialization.jsonObject(with: file)) is [String: Any] else {
            throw InputError.invalidJSON
        }
        return file
    }

    /// Only these harness refusals are known not to have made an import.
    /// Timeouts, malformed receipts and server errors are indeterminate.
    public static func canRetryImport(after error: any Error) -> Bool {
        guard case let .status(code, _)? = error as? APIError else { return false }
        return [400, 401, 403, 404, 413, 415].contains(code)
    }

    public struct Preview: Decodable, Sendable {
        public struct Member: Decodable, Sendable {
            public let name: String
            public let title: String
        }
        public struct App: Decodable, Sendable {
            public let label: String
            public let optional: Bool
        }
        public let name: String
        public let description: String
        public let members: [Member]
        public let chiefOfStaff: String?
        public let rooms: Int
        public let playbooks: Int
        public let routines: Int
        public let apps: [App]
    }

    public struct Scout: Decodable, Sendable {
        public struct Profile: Decodable, Sendable { public let name: String }
        public struct Suggestion: Decodable, Sendable {
            public let roomName: String
            public let manifest: Manifest
            public let reasons: [String: String]?
        }
        public struct Manifest: Codable, Sendable {
            public struct Team: Codable, Sendable {
                public struct Member: Codable, Sendable, Identifiable {
                    public struct Appearance: Codable, Sendable {
                        public let color: String
                        public let mascotExpression: String?
                    }
                    public let key: String
                    public let name: String
                    public let title: String
                    public let description: String
                    public let appearance: Appearance
                    public var id: String { key }
                }
                public let name: String
                public let description: String?
                public fileprivate(set) var members: [Member]
            }
            public let format: String
            public let version: Int
            public fileprivate(set) var team: Team
        }
        public let profile: Profile
        public let suggestion: Suggestion

        /// The reviewed suggestion, with only human-selected community bots added.
        /// The importer still decides which persona fields are portable.
        public func document(adding candidates: [Candidate], selected: Set<String>) throws -> Data {
            var manifest = suggestion.manifest
            var keys = Set(manifest.team.members.map(\.key))
            for candidate in candidates where selected.contains(candidate.slug) {
                let key = "dir-\(candidate.slug)"
                guard keys.insert(key).inserted else { continue }
                manifest.team.members.append(.init(
                    key: key, name: candidate.name,
                    title: candidate.category.isEmpty ? "Community Bot" : candidate.category,
                    description: candidate.prompt, appearance: .init(color: "purple", mascotExpression: nil)
                ))
            }
            let body = try JSONEncoder().encode(manifest)
            guard body.count <= maxBodyBytes else { throw InputError.fileTooLarge }
            return body
        }
    }

    public struct Candidate: Decodable, Sendable, Identifiable {
        public let slug: String
        public let name: String
        public let category: String
        public let prompt: String
        public var id: String { slug }
    }

    public enum Mode: Equatable, Sendable {
        case add, replace, project(folder: String, room: String)

        var query: [URLQueryItem] {
            switch self {
            case .add: return [URLQueryItem(name: "mode", value: "add")]
            case .replace: return [URLQueryItem(name: "mode", value: "replace")]
            case let .project(folder, room):
                return [URLQueryItem(name: "mode", value: "project"),
                        URLQueryItem(name: "cwd", value: folder), URLQueryItem(name: "room", value: room)]
            }
        }
    }

    public enum UndoStep: Equatable, Sendable {
        case deleteRoutine(String), deleteRoom(String), archiveBot(String), restoreBot(String, chief: Bool)
    }

    public struct Receipt: Decodable, Sendable {
        public struct Record: Decodable, Sendable { public let id: String }
        public struct ArchivedBot: Decodable, Sendable {
            public let id: String
            public let chiefOfStaff: Bool
        }
        public let name: String
        public let bots: [Record]
        public let archived: [ArchivedBot]?
        public let group: Record?
        public let groups: [Record]?
        public let routines: [Record]?

        public var roomIDs: [String] { groups?.map(\.id) ?? group.map { [$0.id] } ?? [] }

        /// The web client's order: remove new routines and rooms, archive new
        /// bots without deleting their data, then restore old bots and chiefs.
        public var undoSteps: [UndoStep] {
            let formerTeam = archived ?? []
            var steps: [UndoStep] = (routines ?? []).map { .deleteRoutine($0.id) }
            steps.append(contentsOf: roomIDs.map { .deleteRoom($0) })
            steps.append(contentsOf: bots.map { .archiveBot($0.id) })
            steps.append(contentsOf: formerTeam.filter { !$0.chiefOfStaff }.map { .restoreBot($0.id, chief: false) })
            steps.append(contentsOf: formerTeam.filter(\.chiefOfStaff).map { .restoreBot($0.id, chief: true) })
            return steps
        }
    }

    public static func isAlreadyMissing(_ error: any Error) -> Bool {
        guard case .status(404, _)? = error as? APIError else { return false }
        return true
    }
}

extension CompanionClient {
    public func undoTeamImportStep(_ step: MacTeamImport.UndoStep) async throws -> Bot? {
        do {
            switch step {
            case .deleteRoutine(let id): try await deleteRoutine(id: id)
            case .deleteRoom(let id): try await deleteRoom(id: id)
            case .archiveBot(let id):
                return try await organizeBot(id: id, patch: .init(hidden: true, chiefOfStaff: false))
            case let .restoreBot(id, chief):
                return try await organizeBot(
                    id: id, patch: .init(hidden: false, chiefOfStaff: chief ? true : nil), preserveSectionChief: chief
                )
            }
            return nil
        } catch where MacTeamImport.isAlreadyMissing(error) {
            // A missing newly created record is already gone. A missing
            // archived bot was not restored; the sheet reports that result.
            return nil
        }
    }
}

extension CompanionClient {
    public func previewTeamImport(document: Data) async throws -> MacTeamImport.Preview {
        let answer = try await computerRoute("POST", "/api/teams/preview", body: document)
        return try JSONDecoder().decode(MacTeamImport.Preview.self, from: answer)
    }

    public func scoutTeamImport(folder: String) async throws -> MacTeamImport.Scout {
        let answer = try await computerRoute("GET", "/api/teams/scout", query: [URLQueryItem(name: "cwd", value: folder)])
        return try JSONDecoder().decode(MacTeamImport.Scout.self, from: answer)
    }

    public func teamImportCandidates(folder: String) async throws -> [MacTeamImport.Candidate] {
        struct Directory: Decodable { let directory: [MacTeamImport.Candidate] }
        let answer = try await computerRoute(
            "GET", "/api/teams/scout/directory", query: [URLQueryItem(name: "cwd", value: folder)]
        )
        return try JSONDecoder().decode(Directory.self, from: answer).directory
    }

    public func importTeam(document: Data, mode: MacTeamImport.Mode) async throws -> MacTeamImport.Receipt {
        let answer = try await computerRoute("POST", "/api/teams/import", body: document, query: mode.query, timeout: 120)
        return try JSONDecoder().decode(MacTeamImport.Receipt.self, from: answer)
    }

}
#endif
