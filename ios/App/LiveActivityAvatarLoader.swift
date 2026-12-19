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

        static func == (left: Self, right: Self) -> Bool {
            switch (left, right) {
            case let (.upload(leftPath, leftCrop), .upload(rightPath, rightCrop)):
                return leftCrop == rightCrop && leftPath.utf8.elementsEqual(rightPath.utf8)
            case let (.pack(leftURLs, leftFace), .pack(rightURLs, rightFace)):
                return leftURLs == rightURLs && leftFace.utf8.elementsEqual(rightFace.utf8)
            default:
                return false
            }
        }

        var crop: BotActivityAvatar.Crop {
            switch self {
            case .upload(_, let crop): return crop
            case .pack: return .fit
            }
        }

        init?(bot: Bot, face: String, connection: Connection?) {
            switch bot.avatarCrop ?? .mascot {
            case .mascot, .animated:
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
        func thumbnail(using session: Session, pinnedClient: CompanionClient? = nil, boundedApproval: Bool = false) async throws -> Data? {
            switch self {
            case .upload(let path, _):
                let bytes: Data?
                if let pinnedClient {
                    if boundedApproval { bytes = try await pinnedClient.approvalAvatar(path: path) }
                    else { bytes = try await pinnedClient.avatar(path: path) }
                } else {
                    bytes = await session.avatarData(forPath: path)
                }
                guard let bytes, !Task.isCancelled else { return nil }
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

    typealias Key = LiveActivityCoordinator.ActivityKey

    struct PushedStill {
        let bytes: Data
        let crop: BotActivityAvatar.Crop
        let color: String
    }

    static func pushedStill(for bot: Bot, session: Session, client: CompanionClient,
                            placement: LiveActivityAvatarPlacement) async throws -> PushedStill? {
        guard let source = Source(bot: bot, face: BotState.thinking.rawValue, connection: client.connection),
              let data = try await source.thumbnail(using: session, pinnedClient: client, boundedApproval: placement == .inactiveMac),
              !Task.isCancelled else { return nil }
        return PushedStill(bytes: data, crop: source.crop, color: String(bot.color.prefix(32)))
    }

    func store(_ still: PushedStill, for target: LiveActivityApprovalTarget, pairingID: String) -> BotActivityAvatar? {
        bind(to: pairingID)
        guard let generation else { return nil }
        return cache?.store(still.bytes, crop: still.crop, generation: generation,
                            botId: target.botID, threadId: target.threadID)
    }

    func storeInactiveMac(_ still: PushedStill, for key: PushedActivityAvatarKey, pairingID: String) -> BotActivityAvatar? {
        guard let reference = LiveActivityAvatarCache.pushedMacFiles?.store(still.bytes, for: key, savedPairingID: pairingID)
        else { return nil }
        return BotActivityAvatar(generation: reference.generation, id: reference.id, crop: still.crop, pushedMacApproval: true)
    }

    private struct Preparation: Equatable {
        let target: Session.TranscriptTarget
        let source: Source
    }

    private struct Entry {
        let id = UUID()
        let preparation: Preparation
        let pending: ChatUpdate.PendingApproval?
        let started: Date
        var task: Task<Void, Never>?
        var avatar: BotActivityAvatar?

        func matches(_ pending: ChatUpdate.PendingApproval?) -> Bool {
            if let pending { return self.pending?.matches(pending) == true }
            return self.pending == nil
        }
    }

    private lazy var cache = LiveActivityAvatarCache.shared
    private var entries: [Key: Entry] = [:]
    private var pairingID: String?
    private var generation: UUID?

    func bind(to next: String?) {
        guard pairingID.map({ Data($0.utf8) }) != next.map({ Data($0.utf8) }) else { return }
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

    func retain(_ keys: Set<Key>) {
        for key in Array(entries.keys) where !keys.contains(key) { removeEntry(key: key) }
    }

    func discardInvalid(in session: Session) {
        for (key, entry) in Array(entries) {
            if preparation(for: key, pending: entry.pending, in: session) != entry.preparation {
                removeEntry(key: key)
            }
        }
    }

    func reference(
        for key: Key,
        pending: ChatUpdate.PendingApproval?,
        in session: Session,
        onReady: @escaping @MainActor () -> Void
    ) -> BotActivityAvatar? {
        guard session.status != .unauthorized,
              session.liveActivityApprovalStamp?.utf8.elementsEqual(key.pairingID.utf8) == true,
              let pairing = session.transcriptPairingID else { return nil }
        bind(to: pairing)
        guard let generation,
              let preparation = self.preparation(for: key, pending: pending, in: session) else {
            removeEntry(key: key)
            return nil
        }

        if let entry = entries[key] {
            if entry.preparation == preparation, entry.matches(pending) {
                if let avatar = entry.avatar { return avatar }
                if entry.task != nil || Date().timeIntervalSince(entry.started) < 15 { return nil }
            }
            removeEntry(key: key)
        }
        guard entries.count < 32, entries.values.filter({ $0.task != nil }).count < 4 else { return nil }

        var entry = Entry(preparation: preparation, pending: pending, started: Date())
        let id = entry.id
        entry.task = Task { [weak self, weak session] in
            guard let self, let session, self.entries[key]?.id == id else { return }
            defer {
                if self.entries[key]?.id == id { self.entries[key]?.task = nil }
            }
            guard !Task.isCancelled, self.generation == generation,
                  self.preparation(for: key, pending: pending, in: session) == preparation else {
                self.removeEntry(key: key)
                return
            }
            let bytes = try? await preparation.source.thumbnail(using: session)
            guard self.entries[key]?.id == id else { return }
            guard !Task.isCancelled, self.generation == generation,
                  self.preparation(for: key, pending: pending, in: session) == preparation else {
                self.removeEntry(key: key)
                return
            }
            guard let bytes, let avatar = self.cache?.store(
                bytes, crop: preparation.source.crop, generation: generation,
                botId: key.botID, threadId: key.threadID
            ) else { return }
            self.entries[key]?.avatar = avatar
            onReady()
        }
        entries[key] = entry
        return nil
    }

    private func preparation(
        for key: Key, pending: ChatUpdate.PendingApproval?, in session: Session
    ) -> Preparation? {
        let state = session.state
        guard session.status != .unauthorized,
              session.liveActivityApprovalStamp?.utf8.elementsEqual(key.pairingID.utf8) == true,
              let pairingID, session.transcriptPairingID?.utf8.elementsEqual(pairingID.utf8) == true,
              let bot = state.bots.first(where: { $0.id.utf8.elementsEqual(key.botID.utf8) }),
              let target = session.transcriptTarget(for: .bot(bot), threadID: key.threadID) else { return nil }
        if !bot.threadId.utf8.elementsEqual(key.threadID.utf8) {
            let tasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(key.threadID.utf8) }
            guard pending != nil, tasks.count == 1, tasks[0].archivedAt == nil else { return nil }
        }
        if let pending {
            guard pending.threadID.utf8.elementsEqual(key.threadID.utf8),
                  state.pendingApproval(matching: pending, in: .bot(bot)) != nil else { return nil }
        }

        let face = bot.avatarCrop == .tvface ? key.face(for: bot, pending: pending, in: state).rawValue : ""
        let primary = session.connection
        let connection = [primary, primary?.bridgeConnection].compactMap { $0 }
            .first { $0.id.utf8.elementsEqual(pairingID.utf8) }
        guard let source = Source(bot: bot, face: face, connection: connection) else { return nil }
        return Preparation(target: target, source: source)
    }

    private func removeEntry(key: Key) {
        guard let entry = entries.removeValue(forKey: key) else { return }
        entry.task?.cancel()
        if let avatar = entry.avatar {
            cache?.remove(avatar, botId: key.botID, threadId: key.threadID)
        }
    }

    private func cancelEntries() {
        for entry in entries.values { entry.task?.cancel() }
        entries.removeAll()
    }
}
