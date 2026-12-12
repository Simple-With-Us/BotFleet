// One-file animated avatar manifests (AVAT chunk inside WebP/GIF containers).
//
// Mirrors shared/avatar-manifest.ts so a bot face that plays on the web from a
// pack under public/tv-face/packs/ plays the same ranges on iOS and BotFleetMac.
// Pure Foundation — no UIKit, no AppKit — so `swift test` can cover the wire
// shape without a simulator.

import Foundation

/// Four-character RIFF chunk that carries the avatar manifest.
public let avatarManifestChunk = "AVAT"

/// Bumped when the manifest shape changes incompatibly.
public let avatarManifestFormatVersion = 1

/// Largest manifest chunk the reader will look at, in bytes.
public let avatarManifestMaxBytes = 64 * 1024

/// Contiguous, inclusive run of frames.
public struct AvatarRange: Equatable, Sendable, Codable {
    public var from: Int
    public var to: Int

    public init(from: Int, to: Int) {
        self.from = from
        self.to = to
    }
}

/// What one bot state looks like in a one-file pack.
public struct AvatarState: Equatable, Sendable, Codable {
    public var enter: AvatarRange?
    public var hold: AvatarRange?
    public var returnRange: AvatarRange?

    public init(enter: AvatarRange? = nil, hold: AvatarRange? = nil, return: AvatarRange? = nil) {
        self.enter = enter
        self.hold = hold
        self.returnRange = `return`
    }

    enum CodingKeys: String, CodingKey {
        case enter, hold
        case returnRange = "return"
    }

    /// Alias matching the web pack field name.
    public var `return`: AvatarRange? {
        get { returnRange }
        set { returnRange = newValue }
    }
}

/// Frame geometry for a pack.
public struct AvatarFrameInfo: Equatable, Sendable, Codable {
    public var width: Int
    public var height: Int
    public var count: Int
    public var delayMs: Int

    public init(width: Int, height: Int, count: Int, delayMs: Int) {
        self.width = width
        self.height = height
        self.count = count
        self.delayMs = delayMs
    }
}

/// Embedded one-file avatar manifest.
public struct AvatarManifest: Equatable, Sendable, Codable {
    public var formatVersion: Int
    public var name: String
    public var version: String?
    public var author: String?
    public var file: String?
    public var frame: AvatarFrameInfo
    public var restingFrame: Int
    public var states: [String: AvatarState]

    public init(
        formatVersion: Int,
        name: String,
        version: String? = nil,
        author: String? = nil,
        file: String? = nil,
        frame: AvatarFrameInfo,
        restingFrame: Int,
        states: [String: AvatarState]
    ) {
        self.formatVersion = formatVersion
        self.name = name
        self.version = version
        self.author = author
        self.file = file
        self.frame = frame
        self.restingFrame = restingFrame
        self.states = states
    }
}

/// Wildcard state key for any unnamed bot state.
public let avatarAnyState = "*"

/// One planned step of playback.
public struct AvatarStep: Equatable, Sendable {
    public var range: AvatarRange
    public var mode: Mode
    public var reason: Reason

    public enum Mode: String, Sendable {
        case once
        case loop
    }

    public enum Reason: String, Sendable {
        case enter
        case hold
        case `return`
        case resting
    }

    public init(range: AvatarRange, mode: Mode, reason: Reason) {
        self.range = range
        self.mode = mode
        self.reason = reason
    }
}

public enum AvatarManifestCodec {
    /// Parse manifest JSON text.  Malformed or schema-invalid input returns nil.
    public static func parse(_ text: String) -> AvatarManifest? {
        guard let data = text.data(using: .utf8) else { return nil }
        return parse(data)
    }

    public static func parse(_ data: Data) -> AvatarManifest? {
        let decoder = JSONDecoder()
        guard let raw = try? decoder.decode(AvatarManifest.self, from: data) else { return nil }
        guard raw.formatVersion >= 1 else { return nil }
        guard raw.frame.width > 0, raw.frame.height > 0, raw.frame.count > 0, raw.frame.delayMs > 0 else {
            return nil
        }
        guard raw.restingFrame >= 0, raw.restingFrame < raw.frame.count else { return nil }
        return raw
    }

    /// State entry for `state`, falling back to `*`.
    public static func state(for manifest: AvatarManifest, state: String) -> AvatarState? {
        manifest.states[state] ?? manifest.states[avatarAnyState]
    }

    /// Clamp a range to the frames the file actually has.
    public static func clamp(_ range: AvatarRange, frameCount: Int) -> AvatarRange {
        let last = max(0, frameCount - 1)
        let from = min(max(0, range.from), last)
        let to = min(max(from, range.to), last)
        return AvatarRange(from: from, to: to)
    }

    /// Plan enter / hold / return for a state change.
    public static func planSteps(
        manifest: AvatarManifest,
        fromState: String?,
        toState: String
    ) -> [AvatarStep] {
        var steps: [AvatarStep] = []
        let changed = fromState != toState
        let from = fromState.flatMap { state(for: manifest, state: $0) }
        let to = state(for: manifest, state: toState)

        if changed, let ret = from?.return {
            steps.append(AvatarStep(
                range: clamp(ret, frameCount: manifest.frame.count),
                mode: .once,
                reason: .return
            ))
        }
        if changed, let enter = to?.enter {
            steps.append(AvatarStep(
                range: clamp(enter, frameCount: manifest.frame.count),
                mode: .once,
                reason: .enter
            ))
        }
        if let hold = to?.hold {
            steps.append(AvatarStep(
                range: clamp(hold, frameCount: manifest.frame.count),
                mode: .loop,
                reason: .hold
            ))
        } else {
            let resting = clamp(
                AvatarRange(from: manifest.restingFrame, to: manifest.restingFrame),
                frameCount: manifest.frame.count
            )
            steps.append(AvatarStep(range: resting, mode: .loop, reason: .resting))
        }
        return steps
    }
}

/// Read RIFF/WEBP chunks and extract the AVAT manifest when present.
public enum AvatarWebP {
    public struct Chunk: Sendable {
        public let fourcc: String
        public let data: Data
    }

    public static func parseChunks(_ bytes: Data) -> [Chunk]? {
        guard bytes.count >= 12 else { return nil }
        guard String(data: bytes.subdata(in: 0..<4), encoding: .ascii) == "RIFF" else { return nil }
        guard String(data: bytes.subdata(in: 8..<12), encoding: .ascii) == "WEBP" else { return nil }
        var chunks: [Chunk] = []
        var at = 12
        while at + 8 <= bytes.count {
            let fourccData = bytes.subdata(in: at..<(at + 4))
            guard let fourcc = String(data: fourccData, encoding: .isoLatin1) else { return nil }
            let size = Int(bytes[at + 4])
                | (Int(bytes[at + 5]) << 8)
                | (Int(bytes[at + 6]) << 16)
                | (Int(bytes[at + 7]) << 24)
            let start = at + 8
            guard start + size <= bytes.count else { return nil }
            chunks.append(Chunk(fourcc: fourcc, data: bytes.subdata(in: start..<(start + size))))
            at = start + size + (size % 2)
        }
        return chunks
    }

    public static func extractManifest(from bytes: Data) -> AvatarManifest? {
        guard let chunks = parseChunks(bytes) else { return nil }
        guard let chunk = chunks.first(where: { $0.fourcc == avatarManifestChunk }) else { return nil }
        guard chunk.data.count <= avatarManifestMaxBytes else { return nil }
        return AvatarManifestCodec.parse(chunk.data)
    }
}
