#if canImport(UIKit) && !os(macOS)
import CryptoKit
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// A reference to a prepared still on this device. The payload carries no
/// image bytes, attachment route, server address, credential, or storage path.
struct BotActivityAvatar: Codable, Hashable, Sendable {
    enum Crop: String, Codable, Hashable, Sendable {
        case circle, rounded, square, fit
    }

    var generation: UUID
    var id: UUID
    var crop: Crop
}

struct LiveActivityAvatarCache {
    static let maxDimension = 112
    static let maxBytes = 64 * 1024
    private static let maxEntries = 32

    private struct Scope: Codable {
        let pairingDigest: String
        let generation: UUID
    }

    private let files: ActivityAvatarFile

    static var shared: Self? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.botfleet")
            .map { Self(files: ActivityAvatarFile(container: $0)) }
    }

    /// The widget reads only an image belonging to the current local pairing
    /// generation and the exact conversation named by the activity.
    static func image(for avatar: BotActivityAvatar?, botId: String, threadId: String) -> UIImage? {
        guard let avatar else { return nil }
        return shared?.image(for: avatar, botId: botId, threadId: threadId)
    }

    func image(for avatar: BotActivityAvatar, botId: String, threadId: String) -> UIImage? {
        guard scope?.generation == avatar.generation,
              let data = files.read(filename(for: avatar, botId: botId, threadId: threadId), limit: Self.maxBytes),
              let image = Self.decodeStill(data),
              scope?.generation == avatar.generation else { return nil }
        return image
    }

    func activate(pairingID: String) -> UUID? {
        let pairingDigest = Self.digest(pairingID)
        if let scope, scope.pairingDigest == pairingDigest { return scope.generation }
        guard files.prepareDirectory(), files.deactivate() else { return nil }
        let scope = Scope(pairingDigest: pairingDigest, generation: UUID())
        do {
            try JSONEncoder().encode(scope).write(
                to: files.directory.appendingPathComponent(ActivityAvatarFile.markerName),
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return scope.generation
        } catch {
            return nil
        }
    }

    func deactivate() {
        _ = files.deactivate()
    }

    func store(_ data: Data, crop: BotActivityAvatar.Crop, generation: UUID, botId: String, threadId: String) -> BotActivityAvatar? {
        guard scope?.generation == generation, !data.isEmpty, data.count <= Self.maxBytes else { return nil }
        let avatar = BotActivityAvatar(generation: generation, id: UUID(), crop: crop)
        let url = files.directory.appendingPathComponent(filename(for: avatar, botId: botId, threadId: threadId))
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            files.trim(keeping: Self.maxEntries)
            return avatar
        } catch {
            return nil
        }
    }

    func remove(_ avatar: BotActivityAvatar, botId: String, threadId: String) {
        files.removeAvatar(filename(for: avatar, botId: botId, threadId: threadId))
    }

    private var scope: Scope? {
        guard let data = files.read(ActivityAvatarFile.markerName, limit: 256) else { return nil }
        return try? JSONDecoder().decode(Scope.self, from: data)
    }

    private func filename(for avatar: BotActivityAvatar, botId: String, threadId: String) -> String {
        let identity = Self.digest("\(botId.utf8.count):\(botId)\(threadId.utf8.count):\(threadId)")
        return "\(avatar.generation.uuidString)-\(avatar.id.uuidString)-\(identity).png"
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func decodeStill(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              (CGImageSourceGetType(source) as String?) == UTType.png.identifier,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...maxDimension).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...maxDimension).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return UIImage(cgImage: image)
    }
}
#endif
