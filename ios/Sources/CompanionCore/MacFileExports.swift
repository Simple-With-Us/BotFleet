#if os(macOS)
import Foundation

/// The two files File saves for the computer (BF-2729).
///
/// The paired phone is refused both routes on purpose, because a playbook is
/// imported and exported on the computer.  They are built here, in a file the
/// phone does not compile, and not in the client the phone shares.
public enum MacFileExports {
    /// Every bot on the host as one portable playbook.
    public struct Playbook: Decodable, Equatable, Sendable {
        public let name: String
        public let members: Int
        public let markdown: String

        public init(name: String, members: Int, markdown: String) {
            self.name = name
            self.members = members
            self.markdown = markdown
        }

        /// The playbook's name as one lower-case file word.
        public var fileName: String { "\(MacFileExports.fileWord(name, fallback: "botfleet-team")).md" }
    }

    /// Every conversation on the host, as the harness wrote it.
    public struct Conversations: Sendable {
        public let exportedAt: String
        public let conversationCount: Int
        /// The bots whose record could not be read, so their conversations
        /// are not in the file.  The export says so rather than losing them
        /// quietly.
        public var skippedBotNames: [String] = []
        /// The answer indented for reading.  A string's bytes, a number and
        /// the key order are the harness's own.
        public let file: Data

        /// Dated by the harness's own stamp, as the desktop app named it.
        public var fileName: String { "botfleet-conversations-\(String(exportedAt.prefix(10))).json" }

        /// Reads the harness's answer.  A body without the stamp or the count
        /// is refused, since the file would otherwise be named and announced
        /// by two values that are not there.
        public init(answer: Data) throws {
            guard let object = try? JSONSerialization.jsonObject(with: answer) as? [String: Any],
                  let exportedAt = object["exportedAt"] as? String, !exportedAt.isEmpty,
                  let conversationCount = object["conversationCount"] as? Int else {
                throw MacFileExportError.unreadableAnswer
            }
            self.exportedAt = exportedAt
            self.conversationCount = conversationCount
            file = Data(MacFileExports.indented(answer))
        }

        /// The same file, with the bots left out of it named.
        public func withSkippedBots(_ names: [String]) -> Conversations {
            var copy = self
            copy.skippedBotNames = names
            return copy
        }

        /// How many bots are not in the file.
        public var skippedBotCount: Int { skippedBotNames.count }
    }

    /// A name as one lower-case file word:  letters and digits stay, each run
    /// of anything else becomes one hyphen, and the ends lose theirs.  A name
    /// with nothing left takes the fallback.
    public static func fileWord(_ name: String, fallback: String) -> String {
        var word: [Character] = []
        var between = false
        for character in name.lowercased() {
            guard character.isASCII, character.isLetter || character.isNumber else {
                between = true
                continue
            }
            if between, !word.isEmpty { word.append("-") }
            between = false
            word.append(character)
        }
        return word.isEmpty ? fallback : String(word)
    }

    /// Adds a line break and two spaces of indentation per level to compact or
    /// indented JSON, and changes nothing else:  a string's bytes, a number
    /// and the key order stay.  An empty object or array stays on its line.
    /// `json` is JSON, as `Conversations.init(answer:)` checked first;  a
    /// whitespace byte outside a string is spacing and gives way to the
    /// layout.
    static func indented(_ json: Data) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(json.count + json.count / 2)
        var depth = 0
        var inString = false
        var escaped = false
        // True from an opening bracket until the first byte after it, so the
        // line breaks there once and an empty container is not split.
        var justOpened = false
        func newline() {
            out.append(0x0A)
            out.append(contentsOf: repeatElement(0x20, count: depth * 2))
        }
        func startValue() {
            if justOpened { newline() }
            justOpened = false
        }
        for byte in json {
            if inString {
                out.append(byte)
                if escaped {
                    escaped = false
                } else if byte == 0x5C {
                    escaped = true
                } else if byte == 0x22 {
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x22:
                startValue()
                inString = true
                out.append(byte)
            case 0x7B, 0x5B:
                startValue()
                out.append(byte)
                depth += 1
                justOpened = true
            case 0x7D, 0x5D:
                depth -= 1
                if !justOpened { newline() }
                justOpened = false
                out.append(byte)
            case 0x2C:
                startValue()
                out.append(byte)
                newline()
            case 0x3A:
                startValue()
                out.append(byte)
                out.append(0x20)
            case 0x20, 0x09, 0x0A, 0x0D:
                break
            default:
                startValue()
                out.append(byte)
            }
        }
        return out
    }

    /// Whether a save panel should be a sheet on the main window.  A sheet
    /// needs the window on screen:  with the window closed, or in the Dock,
    /// the panel has to stand alone, or it would wait unseen for as long as
    /// the export is open.
    public static func presentsAsSheet(windowPresent: Bool, windowVisible: Bool, windowMiniaturized: Bool) -> Bool {
        windowPresent && windowVisible && !windowMiniaturized
    }

    /// What the sidebar says after a playbook was saved.
    public static func savedNotice(botCount: Int) -> String {
        "\(botCount) \(botCount == 1 ? "bot" : "bots") exported."
    }

    /// What the sidebar says after a playbook was saved, naming the bots
    /// whose record could not be read and so are not in the file.
    public static func savedNotice(botCount: Int, skippedBotNames: [String]) -> String {
        let exported = "\(botCount) \(botCount == 1 ? "bot" : "bots") exported."
        guard !skippedBotNames.isEmpty else { return exported }
        if skippedBotNames.count == 1 {
            return "\(exported) \(skippedBotNames[0]) was left out because its record could not be read."
        }
        return "\(exported) \(listOf(skippedBotNames)) were left out because their records could not be read."
    }

    /// What the sidebar says after the conversations were saved.
    public static func savedNotice(conversationCount: Int) -> String {
        "\(conversationCount) \(conversationCount == 1 ? "conversation" : "conversations") exported."
    }

    /// What the sidebar says after the conversations were saved, naming the
    /// bots whose record could not be read and so are not in the file.
    public static func savedNotice(conversationCount: Int, skippedBotNames: [String]) -> String {
        let exported = "\(conversationCount) \(conversationCount == 1 ? "conversation" : "conversations") exported."
        guard !skippedBotNames.isEmpty else { return exported }
        if skippedBotNames.count == 1 {
            return "\(exported) \(skippedBotNames[0]) was left out because its record could not be read."
        }
        return "\(exported) \(listOf(skippedBotNames)) were left out because their records could not be read."
    }

    /// Names as a list:  "Ada", "Ada and Bo", "Ada, Bo and Cy".
    private static func listOf(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return "\(names.dropLast().joined(separator: ", ")) and \(names[names.count - 1])"
        }
    }
}

public enum MacFileExportError: Error, Equatable, Sendable, LocalizedError {
    /// The harness answered, but not with the file's shape.
    case unreadableAnswer
    /// A native store bot record cannot be read as the bot whose task list is
    /// the harness's source for the conversations file.
    case unreadableNativeBot
    /// There is no bot to export, which the harness refuses too.
    case noBotsToExport

    public var errorDescription: String? {
        switch self {
        case .unreadableAnswer:
            return "The BotFleet Server answered, but not with the file this app can save."
        case .unreadableNativeBot:
            return "A bot in this Mac's store could not be read, so the conversations file was not saved."
        case .noBotsToExport:
            return "There is no bot to export yet.  Add a bot first."
        }
    }
}

extension CompanionClient {
    /// Every bot on the host as one portable playbook, the file File › Export
    /// Bots… saves.  The export reads the whole roster, so it is given longer
    /// than a call that answers at once.
    public func exportPlaybook() async throws -> MacFileExports.Playbook {
        let body = try JSONSerialization.data(withJSONObject: ["format": "package"])
        let answer = try await computerRoute("POST", "/api/teams/export", body: body, timeout: 120)
        do {
            return try JSONDecoder().decode(MacFileExports.Playbook.self, from: answer)
        } catch {
            throw MacFileExportError.unreadableAnswer
        }
    }

    /// Every conversation on the host, the file File › Export All
    /// Conversations… saves.
    public func exportConversations() async throws -> MacFileExports.Conversations {
        try MacFileExports.Conversations(answer: try await computerRoute("GET", "/api/transcripts/export", timeout: 120))
    }
}
#endif
