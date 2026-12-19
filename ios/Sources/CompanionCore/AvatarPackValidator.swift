// Cross-platform validation for one-file animated WebP avatar packs.
//
// Mirrors `shared/avatar-validator.ts` and checks a candidate file against
// `docs/AVATAR-SECOND-AVATAR-CHECKLIST.md`.  Pure Foundation — no UIKit or
// AppKit — so `swift test` validates the contract without a simulator.

import Foundation

public enum AvatarCheckStatus: String, Equatable, Sendable, Codable {
    case pass
    case warn
    case fail
}

public struct AvatarChecklistRow: Equatable, Identifiable, Sendable, Codable {
    public let id: String
    public let label: String
    public let status: AvatarCheckStatus
    public let detail: String

    public init(id: String, label: String, status: AvatarCheckStatus, detail: String) {
        self.id = id
        self.label = label
        self.status = status
        self.detail = detail
    }
}

public struct AvatarValidationReport: Equatable, Sendable {
    public let fileName: String?
    public let byteCount: Int
    public let isWebP: Bool
    public let isExtendedWebP: Bool
    public let hasManifestChunk: Bool
    public let manifestBytes: Int
    public let manifest: AvatarManifest?
    public let coveredCoreStates: [String]
    public let missingCoreStates: [String]
    public let unknownStates: [String]
    public let hasWildcard: Bool
    public let hasThreePartState: Bool
    public let rangesValid: Bool
    public let checks: [AvatarChecklistRow]
    public let ok: Bool

    public init(
        fileName: String?,
        byteCount: Int,
        isWebP: Bool,
        isExtendedWebP: Bool,
        hasManifestChunk: Bool,
        manifestBytes: Int,
        manifest: AvatarManifest?,
        coveredCoreStates: [String],
        missingCoreStates: [String],
        unknownStates: [String],
        hasWildcard: Bool,
        hasThreePartState: Bool,
        rangesValid: Bool,
        checks: [AvatarChecklistRow],
        ok: Bool
    ) {
        self.fileName = fileName
        self.byteCount = byteCount
        self.isWebP = isWebP
        self.isExtendedWebP = isExtendedWebP
        self.hasManifestChunk = hasManifestChunk
        self.manifestBytes = manifestBytes
        self.manifest = manifest
        self.coveredCoreStates = coveredCoreStates
        self.missingCoreStates = missingCoreStates
        self.unknownStates = unknownStates
        self.hasWildcard = hasWildcard
        self.hasThreePartState = hasThreePartState
        self.rangesValid = rangesValid
        self.checks = checks
        self.ok = ok
    }
}

public enum AvatarPackValidator {
    /// Hard file-size ceiling for shipped one-file packs (2 MiB).
    public static let maxBytes = 2 * 1024 * 1024
    /// Recommended square frame dimension in pixels.
    public static let recommendedSize = 256
    /// Recommended frame delay bounds in milliseconds (~2 to ~60 fps).
    public static let minDelayMs = 16
    public static let maxDelayMs = 500

    /// Known BotState names aligned with `shared/avatar-validator.ts` and `src/lib/mascot.ts`.
    public static let knownBotStates: Set<String> = [
        // Lifecycle
        "sleeping", "waking", "idle", "listening", "thinking", "searching", "working",
        // Reactions
        "excited", "surprised", "suspicious", "angry", "drowsy", "happy", "curious",
        "confused", "bored", "proud", "shy", "sad", "laughing", "scared", "playful", "celebrate",
        // Bot morphs
        "orbit", "radar", "progress",
        // Product cycle
        "spawning", "humming", "loading", "dictating", "writing", "sending", "receiving",
        "uploading", "notifying", "alerting", "dragging", "bouncing", "powering-down",
        // Actions
        "fleet", "crash", "memory", "tools", "routine", "screen", "git", "webhook",
        "computer", "typing", "speaking", "sneaking",
    ]

    /// High-traffic states highlighted on the Studio coverage summary.
    public static let coreAvatarStates: [String] = [
        "thinking", "working", "speaking", "listening", "tools", "computer", "memory",
    ]

    public static func formatBytes(_ byteCount: Int) -> String {
        if byteCount >= 1024 * 1024 {
            return String(format: "%.2f MiB", Double(byteCount) / Double(1024 * 1024))
        }
        return "\(max(1, Int((Double(byteCount) / 1024.0).rounded()))) KiB"
    }

    public static func validate(data: Data, fileName: String? = nil) -> AvatarValidationReport {
        let byteCount = data.count
        let chunks = AvatarWebP.parseChunks(data)
        let isWebP = chunks != nil
        let isExtendedWebP = chunks?.contains(where: { $0.fourcc == "VP8X" }) ?? false
        let hasAnimationChunks = chunks?.contains(where: { $0.fourcc == "ANIM" || $0.fourcc == "ANMF" }) ?? false
        let avatChunk = chunks?.first(where: { $0.fourcc == avatarManifestChunk })
        let hasManifestChunk = avatChunk != nil
        let manifestBytes = avatChunk?.data.count ?? 0
        let manifest: AvatarManifest? = {
            guard let avatChunk, avatChunk.data.count <= avatarManifestMaxBytes else { return nil }
            return AvatarManifestCodec.parse(avatChunk.data)
        }()

        var checks: [AvatarChecklistRow] = []

        checks.append(AvatarChecklistRow(
            id: "container",
            label: "Extended WebP Container",
            status: isWebP && isExtendedWebP ? .pass : .fail,
            detail: !isWebP
                ? "Expected a RIFF/WEBP container."
                : isExtendedWebP
                    ? (hasAnimationChunks
                        ? "Extended WebP (VP8X) with animation chunks."
                        : "Extended WebP (VP8X) detected.")
                    : "Simple WebP lacks a VP8X chunk.\u{00A0} Export an animated WebP so an AVAT manifest can be embedded."
        ))

        checks.append(AvatarChecklistRow(
            id: "size-budget",
            label: "File Size Under 2 MiB",
            status: (byteCount > 0 && byteCount < maxBytes) ? .pass : .fail,
            detail: byteCount == 0
                ? "File is empty."
                : byteCount < maxBytes
                    ? "\(formatBytes(byteCount)) of 2.00 MiB budget."
                    : "\(formatBytes(byteCount)) exceeds the 2.00 MiB budget."
        ))

        let manifestStatus: AvatarCheckStatus
        let manifestDetail: String
        if !hasManifestChunk {
            manifestStatus = .fail
            manifestDetail = "No AVAT chunk found.\u{00A0} File plays as a plain looping image until built with scripts/avatar-build.ts."
        } else if manifestBytes > avatarManifestMaxBytes {
            manifestStatus = .fail
            manifestDetail = "AVAT chunk is \(formatBytes(manifestBytes)), exceeding the 64 KiB cap."
        } else if let manifest {
            manifestStatus = .pass
            manifestDetail = "\(manifest.name) · v\(manifest.formatVersion) (\(formatBytes(manifestBytes)))."
        } else {
            manifestStatus = .fail
            manifestDetail = "AVAT chunk is present but failed manifest schema validation."
        }
        checks.append(AvatarChecklistRow(
            id: "manifest-chunk",
            label: "Embedded AVAT Manifest",
            status: manifestStatus,
            detail: manifestDetail
        ))

        var hasWildcard = false
        var hasThreePartState = false
        var rangesValid = false
        var coveredCoreStates: [String] = []
        var missingCoreStates: [String] = coreAvatarStates
        var unknownStates: [String] = []

        if let manifest {
            let frame = manifest.frame
            let isRecommended = frame.width == recommendedSize && frame.height == recommendedSize
            let isSquare = frame.width == frame.height
            let dimStatus: AvatarCheckStatus = isRecommended ? .pass : ((isSquare && frame.width <= 512) ? .warn : .fail)
            checks.append(AvatarChecklistRow(
                id: "dimensions",
                label: "Frame Dimensions (256×256)",
                status: dimStatus,
                detail: isRecommended
                    ? "256×256 pixels."
                    : (isSquare && frame.width <= 512
                        ? "\(frame.width)×\(frame.height) pixels.\u{00A0} Recommended size is 256×256."
                        : "\(frame.width)×\(frame.height) pixels.\u{00A0} Use a square 256×256 canvas.")
            ))

            let delayOk = frame.delayMs >= minDelayMs && frame.delayMs <= maxDelayMs
            let fps = max(1, Int((1000.0 / Double(frame.delayMs)).rounded()))
            checks.append(AvatarChecklistRow(
                id: "timing",
                label: "Frame Rate & Delay",
                status: delayOk ? .pass : .warn,
                detail: delayOk
                    ? "\(frame.count) frames at \(frame.delayMs) ms (~\(fps) fps)."
                    : "\(frame.count) frames at \(frame.delayMs) ms (~\(fps) fps).\u{00A0} Typical packs use 83 ms (~12 fps)."
            ))

            let restingOk = frame.count > 0 && manifest.restingFrame >= 0 && manifest.restingFrame < frame.count
            checks.append(AvatarChecklistRow(
                id: "resting-frame",
                label: "Resting Frame in Bounds",
                status: restingOk ? .pass : .fail,
                detail: restingOk
                    ? "Frame \(manifest.restingFrame) of 0…\(frame.count - 1)."
                    : "restingFrame \(manifest.restingFrame) is outside 0…\(max(0, frame.count - 1))."
            ))

            hasWildcard = manifest.states[avatarAnyState] != nil
            checks.append(AvatarChecklistRow(
                id: "wildcard",
                label: "Wildcard Fallback State (*)",
                status: hasWildcard ? .pass : .warn,
                detail: hasWildcard
                    ? "Unnamed bot states fall back cleanly to \"*\"."
                    : "Add a \"*\" entry so unnamed bot states keep resting smoothly."
            ))

            var invalidRanges: [String] = []
            for stateName in manifest.states.keys.sorted() {
                guard let entry = manifest.states[stateName] else { continue }
                if entry.enter != nil, entry.hold != nil, entry.return != nil {
                    hasThreePartState = true
                }
                let parts: [(String, AvatarRange?)] = [
                    ("enter", entry.enter),
                    ("hold", entry.hold),
                    ("return", entry.return),
                ]
                for (part, range) in parts {
                    guard let range else { continue }
                    if range.from < 0 || range.to < range.from || range.to >= frame.count {
                        invalidRanges.append("\(stateName).\(part) (\(range.from)…\(range.to))")
                    }
                }
            }
            rangesValid = invalidRanges.isEmpty
            checks.append(AvatarChecklistRow(
                id: "ranges",
                label: "State Frame Ranges Valid",
                status: rangesValid ? .pass : .fail,
                detail: rangesValid
                    ? "Checked \(manifest.states.count) state definition(s) within 0…\(frame.count - 1)."
                    : "Out-of-bounds range(s): \(invalidRanges.joined(separator: ", "))."
            ))

            checks.append(AvatarChecklistRow(
                id: "choreography",
                label: "Transition Choreography",
                status: hasThreePartState ? .pass : .warn,
                detail: hasThreePartState
                    ? "Includes enter/hold/return ranges for smooth transitions."
                    : "Hold-only pack.\u{00A0} Adding enter and return ranges smooths state changes."
            ))

            let namedStates = manifest.states.keys.filter { $0 != avatarAnyState }.sorted()
            unknownStates = namedStates.filter { !knownBotStates.contains($0) }
            coveredCoreStates = coreAvatarStates.filter { manifest.states[$0] != nil }
            missingCoreStates = coreAvatarStates.filter { manifest.states[$0] == nil }
            checks.append(AvatarChecklistRow(
                id: "vocabulary",
                label: "BotState Vocabulary & Coverage",
                status: unknownStates.isEmpty ? .pass : .warn,
                detail: unknownStates.isEmpty
                    ? "All \(namedStates.count) named state(s) match BotState.\u{00A0} Core covered: \(coveredCoreStates.count)/\(coreAvatarStates.count)."
                    : "Unknown state name(s): \(unknownStates.joined(separator: ", ")).\u{00A0} Core covered: \(coveredCoreStates.count)/\(coreAvatarStates.count)."
            ))
        }

        let ok = checks.allSatisfy { $0.status != .fail }
        return AvatarValidationReport(
            fileName: fileName,
            byteCount: byteCount,
            isWebP: isWebP,
            isExtendedWebP: isExtendedWebP,
            hasManifestChunk: hasManifestChunk,
            manifestBytes: manifestBytes,
            manifest: manifest,
            coveredCoreStates: coveredCoreStates,
            missingCoreStates: missingCoreStates,
            unknownStates: unknownStates,
            hasWildcard: hasWildcard,
            hasThreePartState: hasThreePartState,
            rangesValid: rangesValid,
            checks: checks,
            ok: ok
        )
    }
}
