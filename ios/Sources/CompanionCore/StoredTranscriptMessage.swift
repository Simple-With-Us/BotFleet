import CoreFoundation
import Foundation

/// The text and structured fields of a native message row.
struct StoredTranscriptMessage {
    /// These fields come from the native row's columns.
    static let columnKeys: Set<String> = ["id", "at", "role", "kind", "text", "model"]

    var text: String?
    var metadata: [String: Any]

    init(_ record: MessageRecord) {
        // An older import stored the entire envelope in content for
        // messages with NULL text.  That path never saved separate metadata.
        if record.metadataJSON == nil,
           let envelope = Self.object(record.content),
           Self.matchesEnvelope(envelope, id: record.id, role: record.role, kind: record.kind, createdAt: record.createdAt),
           record.kind != "text" || envelope["text"] == nil || envelope["text"] is NSNull {
            text = envelope["text"] as? String
            metadata = Self.metadata(in: envelope)
        } else {
            text = record.content.isEmpty && record.kind != "text" ? nil : record.content
            metadata = record.metadataJSON.flatMap(Self.object).map(Self.metadata(in:)) ?? [:]
        }
    }

    static func object(_ json: String) -> [String: Any]? {
        guard json.first(where: { !$0.isWhitespace }) == "{" else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
    }

    static func matchesEnvelope(_ object: [String: Any], id: String, role: String, kind: String, createdAt: Double) -> Bool {
        guard let at = object["at"] as? NSNumber,
              CFGetTypeID(at) != CFBooleanGetTypeID(),
              let envelopeId = object["id"] as? String, envelopeId == id,
              let envelopeRole = object["role"] as? String, envelopeRole == role,
              let envelopeKind = object["kind"] as? String, envelopeKind == kind,
              object["text"] == nil || object["text"] is NSNull || object["text"] is String else { return false }
        return at.doubleValue.isFinite && seconds(fromLegacyTime: at.doubleValue) == createdAt
    }

    static func seconds(fromLegacyTime time: Double) -> Double {
        time > 10_000_000_000 ? time / 1_000 : time
    }

    static func metadata(in object: [String: Any]) -> [String: Any] {
        object.filter { !columnKeys.contains($0.key) }
    }
}
