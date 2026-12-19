#if os(macOS)
import Foundation

public struct MacStepPage: Decodable, Sendable {
    public let events: [MacStepEvent]
    public let older: Bool
    public let totalRuntime: Int

    private struct Entry: Decodable {
        let kind: String
        let at: String
        let data: MacStepEvent
    }

    private struct Total: Decodable {
        let runtime: Int
        let native: Int
    }

    private enum CodingKeys: String, CodingKey { case entries, older, total }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let total = try container.decode(Total.self, forKey: .total)
        older = try container.decode(Bool.self, forKey: .older)
        let entries = try container.decode([Entry].self, forKey: .entries)
        guard total.native == 0,
              total.runtime >= entries.count,
              total.runtime <= MacStepWire.maxSafeInteger,
              entries.count <= MacStepWire.maxPageLimit,
              entries.allSatisfy({ $0.kind == "runtime" && $0.at.utf8.elementsEqual($0.data.createdAt.utf8) })
        else { throw MacStepWire.malformed }
        totalRuntime = total.runtime
        events = entries.map(\.data)
    }
}

public struct MacStepEvent: Decodable, Sendable {
    public struct Usage: Decodable, Sendable {
        public let input: Int
        public let output: Int?

        private enum CodingKeys: String, CodingKey { case input, output }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            input = try container.decode(Int.self, forKey: .input)
            output = try container.decodeIfPresent(Int.self, forKey: .output)
            guard (0...MacStepWire.maxSafeInteger).contains(input),
                  (0...MacStepWire.maxSafeInteger).contains(output ?? 0)
            else { throw MacStepWire.malformed }
        }
    }

    public let eventId: String
    public let threadId: String
    public let createdAt: String
    public let type: String
    public let turnId: String?
    public let itemId: String?
    public let itemType: String?
    public let title: String?
    public let target: String?
    public let detail: String?
    public let message: String?
    public let source: String?
    public let preview: String?
    public let text: String?
    public let stopReason: String?
    public let ok: Bool?
    public let usage: Usage?

    private enum CodingKeys: String, CodingKey {
        case eventId, threadId, createdAt, type, turnId, itemId, itemType
        case title, target, detail, message, source, preview, text, stopReason, ok, usage
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let eventType = try container.decode(String.self, forKey: .type)
        let threadID = try container.decode(String.self, forKey: .threadId)
        let timestamp = try container.decode(String.self, forKey: .createdAt)
        let eventID = try container.decode(String.self, forKey: .eventId)
        let turnID = try container.decodeIfPresent(String.self, forKey: .turnId)
        let itemID = try container.decodeIfPresent(String.self, forKey: .itemId)
        guard MacStepWire.isIdentifier(eventID, limit: 512),
              MacStepWire.isThreadID(threadID),
              MacStepWire.isTimestamp(timestamp),
              MacStepWire.isIdentifier(eventType, limit: 96),
              eventType != "content.delta",
              turnID.map({ MacStepWire.isIdentifier($0, limit: 200) }) ?? true,
              itemID.map({ MacStepWire.isIdentifier($0, limit: 256) }) ?? true
        else { throw MacStepWire.malformed }

        func headline(_ key: CodingKeys, for isRelevant: Bool) throws -> String? {
            // Display metadata varies across drivers, while identity and size checks stay strict.
            guard isRelevant, let value = try? container.decode(String.self, forKey: key) else { return nil }
            guard value.utf16.count <= MacStepWire.maxHeadlineLength else { throw MacStepWire.malformed }
            return value
        }

        // Each event type owns its fields. Older drivers can attach unrelated
        // metadata with the same keys and different value types.
        let itemStarted = eventType == "item.started"
        let itemCompleted = eventType == "item.completed"
        let turnCompleted = eventType == "turn.completed"
        let contextInjected = eventType == "context.injected"
        let stepType = try headline(.itemType, for: itemStarted || itemCompleted || eventType == "item.updated")
        let toolCompleted = itemCompleted && stepType == "tool"

        eventId = eventID
        threadId = threadID
        createdAt = timestamp
        type = eventType
        turnId = turnID
        itemId = itemID
        itemType = stepType
        title = try headline(.title, for: itemStarted || toolCompleted)
        target = try headline(.target, for: itemStarted)
        detail = try headline(.detail, for: toolCompleted)
        message = try headline(.message, for: eventType == "runtime.error" || eventType == "runtime.notice")
        source = try headline(.source, for: contextInjected || eventType == "request.resolved")
        preview = try headline(.preview, for: contextInjected)
        text = try headline(.text, for: itemCompleted && stepType == "assistant_text")
        stopReason = try headline(.stopReason, for: turnCompleted)
        ok = turnCompleted || toolCompleted ? (try? container.decode(Bool.self, forKey: .ok)) : nil
        do {
            usage = turnCompleted ? try container.decodeIfPresent(Usage.self, forKey: .usage) : nil
        } catch is DecodingError {
            // A driver with a different token report leaves the counts unknown.
            usage = nil
        }
    }
}

public struct MacStepDetails: Decodable, Sendable {
    public struct Field: Decodable, Sendable {
        public let text: String
        public let length: Int
        public let truncated: Bool

        private enum CodingKeys: String, CodingKey { case text, length, truncated }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            text = try container.decode(String.self, forKey: .text)
            length = try container.decode(Int.self, forKey: .length)
            truncated = try container.decode(Bool.self, forKey: .truncated)
            // Redaction can change the visible length independently of truncation.
            guard text.utf16.count <= 32 * 1024,
                  (0...MacStepWire.maxSafeInteger).contains(length)
            else { throw MacStepWire.malformed }
        }
    }

    public let threadId: String
    public let itemId: String
    public let turnId: String
    public let at: String
    public let input: Field?
    public let output: Field?
    public let text: Field?

    private enum CodingKeys: String, CodingKey {
        case threadId, itemId, turnId, scopedToTurn, at, input, output, text
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        threadId = try container.decode(String.self, forKey: .threadId)
        itemId = try container.decode(String.self, forKey: .itemId)
        turnId = try container.decode(String.self, forKey: .turnId)
        at = try container.decode(String.self, forKey: .at)
        input = try container.decodeIfPresent(Field.self, forKey: .input)
        output = try container.decodeIfPresent(Field.self, forKey: .output)
        text = try container.decodeIfPresent(Field.self, forKey: .text)
        guard try container.decode(Bool.self, forKey: .scopedToTurn),
              MacStepWire.isThreadID(threadId),
              MacStepWire.isTurnID(turnId),
              MacStepWire.isItemPathSegment(itemId),
              MacStepWire.isTimestamp(at),
              input != nil || output != nil || text != nil
        else { throw MacStepWire.malformed }
    }
}

private enum MacStepWire {
    static let maxPageLimit = 2_000
    static let maxHeadlineLength = 2_000
    static let maxSafeInteger = 9_007_199_254_740_991
    static let malformed = APIError.transport("The computer sent an unreadable conversation steps response.")
    // A trajectory tail can span two 8 MiB server read windows.
    static let pageBytes = 20 * 1024 * 1024
    // Up to three 32 Ki UTF-16 fields, with at most six JSON bytes per unit.
    static let detailsBytes = 640 * 1024
    private static let wholeSecond = Date.ISO8601FormatStyle()
    private static let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    static func decode<T: Decodable>(_ type: T.Type, from data: Data, maxBytes: Int) throws -> T {
        guard data.count <= maxBytes else { throw malformed }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw malformed
        }
    }

    static func isIdentifier(_ value: String, limit: Int) -> Bool {
        !value.isEmpty && value.utf16.count <= limit && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func isThreadID(_ value: String) -> Bool {
        isASCIIIdentifier(value, limit: 256, turnPunctuation: false)
    }

    static func isTurnID(_ value: String) -> Bool {
        isASCIIIdentifier(value, limit: 200, turnPunctuation: true)
    }

    private static func isASCIIIdentifier(_ value: String, limit: Int, turnPunctuation: Bool) -> Bool {
        guard !value.isEmpty, value.utf8.count <= limit else { return false }
        return value.utf8.allSatisfy { byte in
            switch byte {
            case 45, 48...57, 65...90, 95, 97...122: return true
            case 46, 58: return turnPunctuation
            default: return false
            }
        }
    }

    static func isItemPathSegment(_ value: String) -> Bool {
        isIdentifier(value, limit: 256) && value != "." && value != ".." &&
            value.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\%?#")) == nil
    }

    static func isTimestamp(_ value: String) -> Bool {
        guard value.utf8.last == 90 else { return false }
        let style: Date.ISO8601FormatStyle
        switch value.utf8.count {
        case 20: style = wholeSecond
        case 24: style = fractional
        default: return false
        }
        guard let date = try? style.parse(value) else { return false }
        // Some date parsers normalize invalid calendar components. Compare
        // the whole second so floating-point rounding can't alter milliseconds.
        return wholeSecond.format(date) == "\(value.prefix(19))Z"
    }
}

extension CompanionClient {
    public func conversationSteps(threadID: String, limit: Int) async throws -> MacStepPage {
        guard MacStepWire.isThreadID(threadID), (1...MacStepWire.maxPageLimit).contains(limit) else {
            throw APIError.badURL
        }
        let answer = try await computerRoute(
            "GET",
            "/api/threads/\(threadID)/events",
            query: [URLQueryItem(name: "view", value: "trajectory"), URLQueryItem(name: "limit", value: String(limit))],
            expectedDirectStatus: 200
        )
        let page = try MacStepWire.decode(MacStepPage.self, from: answer, maxBytes: MacStepWire.pageBytes)
        guard page.events.count <= limit,
              page.events.allSatisfy({ $0.threadId.utf8.elementsEqual(threadID.utf8) })
        else { throw MacStepWire.malformed }
        return page
    }

    public func conversationStepDetails(threadID: String, turnID: String, itemID: String) async throws -> MacStepDetails {
        guard MacStepWire.isThreadID(threadID), MacStepWire.isTurnID(turnID),
              MacStepWire.isItemPathSegment(itemID)
        else { throw APIError.badURL }
        let answer = try await computerRoute(
            "GET",
            "/api/threads/\(threadID)/items/\(itemID)/io",
            query: [URLQueryItem(name: "turnId", value: turnID), URLQueryItem(name: "scope", value: "turn")],
            expectedDirectStatus: 200
        )
        let details = try MacStepWire.decode(MacStepDetails.self, from: answer, maxBytes: MacStepWire.detailsBytes)
        guard details.threadId.utf8.elementsEqual(threadID.utf8),
              details.turnId.utf8.elementsEqual(turnID.utf8),
              details.itemId.utf8.elementsEqual(itemID.utf8)
        else { throw MacStepWire.malformed }
        return details
    }
}
#endif
