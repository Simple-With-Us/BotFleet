#if canImport(CryptoKit)
import CryptoKit
import Foundation

/// Artwork from a verified remote approval. Only its bounded card identity is
/// used to look up app-written files in the widget. No credentials or URLs.
struct PushedActivityAvatarKey: Sendable {
    static let lifetime: TimeInterval = 60
    let since: Date
    let digest: String

    init?(pairingID: String?, botID: String, threadID: String, requestID: String?,
          messageID: String?, isPermission: Bool, since: Date) {
        guard let pairingID, !pairingID.hasPrefix("local:"), let requestID, let messageID,
              [pairingID, botID, threadID, requestID, messageID].allSatisfy({
                  (1...512).contains($0.utf8.count) && !$0.utf8.contains(0)
              }), since.timeIntervalSinceReferenceDate.isFinite else { return nil }
        self.since = since
        let fields = [pairingID, botID, threadID, requestID, messageID,
                      isPermission ? "permission" : "question", String(since.timeIntervalSinceReferenceDate.bitPattern)]
        digest = Self.hash(fields.map { "\($0.utf8.count):\($0)" }.joined())
    }

    func isFresh(at now: Date) -> Bool {
        let age = now.timeIntervalSince(since)
        return age >= -5 && age < Self.lifetime
    }

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// State for the inactive Mac only. The selected host continues to use its
/// own directory and marker even when this scope is replaced or revoked.
struct PushedActivityAvatarFile {
    struct Reference: Equatable {
        let generation: UUID
        let id: UUID
    }

    private struct Scope: Codable, Equatable {
        let savedPairingDigest: String
        let generation: UUID
    }

    private let files: ActivityAvatarFile

    init(container: URL) {
        files = ActivityAvatarFile(container: container, namespace: .pushedMacApproval)
    }

    func store(_ bytes: Data, for key: PushedActivityAvatarKey, savedPairingID: String,
               now: Date = Date()) -> Reference? {
        guard key.isFresh(at: now), let generation = activate(savedPairingID: savedPairingID) else { return nil }
        let reference = Reference(generation: generation, id: UUID())
        let filename = name(for: reference, key: key)
        guard files.writeVerified(bytes, to: filename) else { return nil }
        guard scope?.generation == generation else {
            files.removeAvatar(filename)
            return nil
        }
        files.trim(keeping: 8)
        return reference
    }

    func read(_ reference: Reference, for key: PushedActivityAvatarKey, limit: Int,
              now: Date = Date()) -> Data? {
        guard key.isFresh(at: now), scope?.generation == reference.generation,
              let data = files.read(name(for: reference, key: key), limit: limit),
              scope?.generation == reference.generation else { return nil }
        return data
    }

    func authorizes(_ reference: Reference, for key: PushedActivityAvatarKey) -> Bool {
        key.isFresh(at: Date()) && scope?.generation == reference.generation
    }

    func revoke() {
        _ = files.deactivate()
    }

    func keepOnly(savedPairingID: String) {
        if scope?.savedPairingDigest != PushedActivityAvatarKey.hash(savedPairingID) { revoke() }
    }

    private func activate(savedPairingID: String) -> UUID? {
        guard (1...256).contains(savedPairingID.utf8.count) else { return nil }
        let digest = PushedActivityAvatarKey.hash(savedPairingID)
        if let scope, scope.savedPairingDigest == digest { return scope.generation }
        guard files.prepareDirectory(), files.deactivate() else { return nil }
        let scope = Scope(savedPairingDigest: digest, generation: UUID())
        guard let data = try? JSONEncoder().encode(scope),
              files.writeVerified(data, to: ActivityAvatarFile.markerName) else { return nil }
        return scope.generation
    }

    private var scope: Scope? {
        guard let data = files.read(ActivityAvatarFile.markerName, limit: 256) else { return nil }
        return try? JSONDecoder().decode(Scope.self, from: data)
    }

    private func name(for reference: Reference, key: PushedActivityAvatarKey) -> String {
        "\(reference.generation.uuidString)-\(reference.id.uuidString)-\(key.digest).png"
    }
}
#endif
