import CompanionCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Prepare a small local still without making ActivityKit wait on an upload
/// read or on image decompression. The widget never accesses this loader.
@MainActor
final class LiveActivityAvatarLoader {
    private enum Source: Equatable, Sendable {
        case upload(path: String, crop: BotActivityAvatar.Crop)
        case pack(urls: [URL], face: String)

        var crop: BotActivityAvatar.Crop {
            switch self {
            case .upload(_, let crop): return crop
            case .pack: return .fit
            }
        }

        init?(bot: Bot, face: String, connection: Connection?) {
            switch bot.avatarCrop ?? .mascot {
            case .mascot:
                return nil
            case .tvface:
                let host = connection.flatMap { connection in
                    TVFaceOneFilePacks.companionBase(host: connection.host, port: connection.port)
                }
                let hosts = host.map { [TVFaceOneFilePacks.AssetHost.companion(base: $0), .githubRaw] } ?? [.githubRaw]
                let urls = hosts.compactMap { TVFaceOneFilePacks.packURL(color: bot.color, state: face, host: $0) }
                guard !urls.isEmpty else { return nil }
                self = .pack(urls: urls, face: face)
            case .circle, .rounded, .square:
                guard let path = bot.avatarUrl,
                      let crop = BotActivityAvatar.Crop(rawValue: bot.avatarCrop?.rawValue ?? "") else { return nil }
                self = .upload(path: path, crop: crop)
            }
        }

        @MainActor
        func thumbnail(using session: Session) async -> Data? {
            switch self {
            case .upload(let path, _):
                guard let bytes = await session.avatarData(forPath: path), !Task.isCancelled else { return nil }
                return await Task.detached(priority: .utility) { Self.makeStill(bytes) }.value
            case .pack(let urls, let face):
                return await Task.detached(priority: .utility) { () -> Data? in
                    // The app's pack player already downloads public packs.
                    // Use a cached still and leave all download policy there.
                    for url in urls {
                        var request = URLRequest(url: url)
                        request.setValue("BotFleet-Native-TVFace/1.0", forHTTPHeaderField: "User-Agent")
                        guard let bytes = URLCache.shared.cachedResponse(for: request)?.data,
                              let still = Self.makeStill(bytes, face: face) else { continue }
                        return still
                    }
                    return nil
                }.value
            }
        }

        private nonisolated static func makeStill(_ bytes: Data, face: String? = nil) -> Data? {
            guard !bytes.isEmpty, bytes.count <= ChatAttachments.imageMaxBytes,
                  let imageSource = CGImageSourceCreateWithData(bytes as CFData, [
                    kCGImageSourceShouldCache: false,
                  ] as CFDictionary) else { return nil }

            var index = 0
            if let face, let manifest = AvatarWebP.extractManifest(from: bytes) {
                let hold = AvatarManifestCodec.planSteps(manifest: manifest, fromState: nil, toState: face).last
                index = hold?.range.from ?? manifest.restingFrame
            }

            guard (0..<CGImageSourceGetCount(imageSource)).contains(index),
                  let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...8192).contains(width),
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...8192).contains(height),
                  let image = CGImageSourceCreateThumbnailAtIndex(imageSource, index, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: LiveActivityAvatarCache.maxDimension,
                  ] as CFDictionary) else { return nil }

            let result = NSMutableData()
            guard let png = CGImageDestinationCreateWithData(result, UTType.png.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(png, image, nil)
            guard CGImageDestinationFinalize(png), result.length <= LiveActivityAvatarCache.maxBytes else { return nil }
            return result as Data
        }
    }

    private struct Entry {
        let id = UUID()
        let botId: String
        let threadId: String
        let source: Source
        let started: Date
        var task: Task<Void, Never>?
        var avatar: BotActivityAvatar?
    }

    private lazy var cache = LiveActivityAvatarCache.shared
    private var entries: [Data: Entry] = [:]
    private var pairingID: String?
    private var generation: UUID?

    func bind(to next: String?) {
        guard pairingID != next else { return }
        cancelEntries()
        pairingID = next
        if let next {
            generation = cache?.activate(pairingID: next)
        } else {
            generation = nil
            cache?.deactivate()
        }
    }

    func invalidate() {
        cancelEntries()
        pairingID = nil
        generation = nil
        cache?.deactivate()
    }

    func retain(botIDs: Set<String>) {
        let keys = Set(botIDs.map { Data($0.utf8) })
        for key in Array(entries.keys) where !keys.contains(key) { removeEntry(key: key) }
    }

    func reference(
        for bot: Bot,
        in session: Session,
        onReady: @escaping @MainActor () -> Void
    ) -> BotActivityAvatar? {
        guard session.status != .unauthorized else { return nil }
        let pairing = session.transcriptPairingID
        bind(to: pairing)
        guard let pairing, let generation else { return nil }
        guard let current = session.state.bot(bot.id),
              current.id.utf8.elementsEqual(bot.id.utf8),
              current.threadId.utf8.elementsEqual(bot.threadId.utf8),
              current.avatarUrl == bot.avatarUrl, current.avatarCrop == bot.avatarCrop, current.color == bot.color else { return nil }
        let key = Data(bot.id.utf8)
        let source = source(for: current, in: session)
        if let entry = entries[key] {
            if entry.threadId.utf8.elementsEqual(bot.threadId.utf8), entry.source == source {
                if let avatar = entry.avatar { return avatar }
                if entry.task != nil || Date().timeIntervalSince(entry.started) < 15 { return nil }
            }
            removeEntry(key: key)
        }
        guard let source, entries.count < 32,
              entries.values.filter({ $0.task != nil }).count < 4 else { return nil }

        var entry = Entry(botId: bot.id, threadId: bot.threadId, source: source, started: Date())
        let id = entry.id
        entry.task = Task { [weak self, weak session] in
            guard let session else { return }
            let bytes = await source.thumbnail(using: session)
            guard let self, self.entries[key]?.id == id else { return }
            self.entries[key]?.task = nil
            guard let bytes, !Task.isCancelled, self.generation == generation,
                  session.transcriptPairingID == pairing, session.status != .unauthorized,
                  let current = session.state.bot(bot.id), current.id.utf8.elementsEqual(bot.id.utf8),
                  current.threadId.utf8.elementsEqual(bot.threadId.utf8)
            else { return }
            guard self.source(for: current, in: session) == source,
                  let avatar = self.cache?.store(bytes, crop: source.crop, generation: generation, botId: bot.id, threadId: bot.threadId)
            else { return }
            self.entries[key]?.avatar = avatar
            onReady()
        }
        entries[key] = entry
        return nil
    }

    private func source(for bot: Bot, in session: Session) -> Source? {
        let face = bot.avatarCrop == .tvface
            ? BotState.forBot(bot, last: session.state.visibleTranscript(forThread: bot.threadId).last).rawValue
            : ""
        return Source(bot: bot, face: face, connection: session.connection)
    }

    private func removeEntry(key: Data) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        entry.task?.cancel()
        if let avatar = entry.avatar {
            cache?.remove(avatar, botId: entry.botId, threadId: entry.threadId)
        }
    }

    private func cancelEntries() {
        for entry in entries.values { entry.task?.cancel() }
        entries.removeAll()
    }
}
