import Foundation

/// A saved user recording in a specific conversation on a specific connection.
public struct MacSavedRecording: Hashable, Sendable {
    public let target: MacComposerTarget
    public let messageID: String
    let recording: IncomingRecording

    public init?(message: Message, target: MacComposerTarget) {
        guard Self.isRouteID(target.threadId), Self.isRouteID(message.id),
              message.kind == .text, message.role == .user, message.queued != true, message.queueId != message.id,
              let recording = message.recording, recording.mime == "audio/wav" else { return nil }
        if target.address.host == .nativeThisMac, Self.legacyFilename(for: recording) == nil { return nil }
        self.target = target
        self.messageID = message.id
        self.recording = recording
    }

    public func matches(target: MacComposerTarget?, message: Message?) -> Bool {
        guard let target, let message else { return false }
        return Self(message: message, target: target) == self
    }

    static func isRouteID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }
    }

    /// Old harness rows retain this generated reference when imported locally.
    static func legacyFilename(for recording: IncomingRecording) -> String? {
        let prefix = "/api/attachments/"
        guard recording.engine == "apple-on-device",
              recording.path.hasPrefix(prefix), recording.path.hasSuffix(".wav") else { return nil }
        let stem = String(recording.path.dropFirst(prefix.count).dropLast(4))
        guard UUID(uuidString: stem)?.uuidString.lowercased() == stem else { return nil }
        return stem + ".wav"
    }

    /// Check the WAV container before handing it to the audio decoder.
    static func isWAV(_ data: Data) -> Bool {
        guard (44...ChatAttachments.fileMaxBytes).contains(data.count),
              data.prefix(4).elementsEqual("RIFF".utf8),
              data.dropFirst(8).prefix(4).elementsEqual("WAVE".utf8) else { return false }
        let riffLength = data.dropFirst(4).prefix(4).enumerated().reduce(UInt32(0)) {
            $0 | (UInt32($1.element) << (8 * $1.offset))
        }
        return riffLength == UInt32(data.count - 8)
    }
}
