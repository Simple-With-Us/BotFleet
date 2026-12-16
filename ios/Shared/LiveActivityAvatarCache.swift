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

    let directory: URL

    static var shared: Self? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.app.botfleet")
            .map { Self(directory: $0.appendingPathComponent("live-activity-avatars-v1", isDirectory: true)) }
    }

    /// The widget reads only an image belonging to the current local pairing
    /// generation and the exact conversation named by the activity.
    static func image(for avatar: BotActivityAvatar?, botId: String, threadId: String) -> UIImage? {
        guard let avatar else { return nil }
        return shared?.image(for: avatar, botId: botId, threadId: threadId)
    }

    func image(for avatar: BotActivityAvatar, botId: String, threadId: String) -> UIImage? {
        guard scope?.generation == avatar.generation,
              let data = Self.read(file(for: avatar, botId: botId, threadId: threadId), limit: Self.maxBytes),
              let image = Self.decodeStill(data),
              scope?.generation == avatar.generation else { return nil }
        return image
    }

    func activate(pairingID: String) -> UUID? {
        let pairingDigest = Self.digest(pairingID)
        if let scope, scope.pairingDigest == pairingDigest { return scope.generation }
        deactivate()
        let scope = Scope(pairingDigest: pairingDigest, generation: UUID())
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(scope).write(
                to: marker,
                options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            )
            return scope.generation
        } catch {
            return nil
        }
    }

    func deactivate() {
        // Remove the authorization marker first so an old reference cannot
        // read remaining files while they are being deleted.
        try? FileManager.default.removeItem(at: marker)
        try? FileManager.default.removeItem(at: directory)
    }

    func store(_ data: Data, crop: BotActivityAvatar.Crop, generation: UUID, botId: String, threadId: String) -> BotActivityAvatar? {
        guard scope?.generation == generation, !data.isEmpty, data.count <= Self.maxBytes else { return nil }
        let avatar = BotActivityAvatar(generation: generation, id: UUID(), crop: crop)
        let url = file(for: avatar, botId: botId, threadId: threadId)
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            trim()
            return avatar
        } catch {
            return nil
        }
    }

    func remove(_ avatar: BotActivityAvatar, botId: String, threadId: String) {
        try? FileManager.default.removeItem(at: file(for: avatar, botId: botId, threadId: threadId))
    }

    private var marker: URL { directory.appendingPathComponent("active.json") }

    private var scope: Scope? {
        guard let data = Self.read(marker, limit: 256) else { return nil }
        return try? JSONDecoder().decode(Scope.self, from: data)
    }

    private func file(for avatar: BotActivityAvatar, botId: String, threadId: String) -> URL {
        let identity = Self.digest("\(botId.utf8.count):\(botId)\(threadId.utf8.count):\(threadId)")
        return directory.appendingPathComponent("\(avatar.generation.uuidString)-\(avatar.id.uuidString)-\(identity).png")
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func read(_ url: URL, limit: Int) -> Data? {
        guard let resource = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              resource.isRegularFile == true, resource.isSymbolicLink != true,
              let size = resource.fileSize, (1...limit).contains(size),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count == size else { return nil }
        return data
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

    private func trim() {
        let key = URLResourceKey.contentModificationDateKey
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [key])) ?? []
        let images = files.filter { $0.pathExtension == "png" }
        guard images.count > Self.maxEntries else { return }
        let oldest = images.map { url in
            (url, (try? url.resourceValues(forKeys: [key]).contentModificationDate) ?? .distantPast)
        }.sorted { $0.1 < $1.1 }
        for (url, _) in oldest.prefix(images.count - Self.maxEntries) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}
#endif
