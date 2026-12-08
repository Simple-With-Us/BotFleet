// The rules the native Mac app's composer follows before a file goes out with
// a message:  what may be attached, what kind it is, and what the person is
// told when it may not.
//
// The rules live here, beside the phone's own attachment rules in
// `ChatAttachments`,  so they can be unit-tested without an app, a file
// system or a harness.

import Foundation

/// One file the person wants to attach, judged on its own terms.
public struct MacAttachmentCandidate: Sendable, Equatable {
    /// The file's name, without a path.
    public var name: String
    /// The content type the file holds, read from its bytes or its name.
    public var mime: String
    /// How many bytes the file holds.
    public var byteCount: Int

    public init(name: String, mime: String, byteCount: Int) {
        self.name = name
        self.mime = mime
        self.byteCount = byteCount
    }
}

/// What the rules say about one candidate file.
public enum MacAttachmentAssessment: Sendable, Equatable {
    /// The file may be attached, as an image or as a plain file.
    case accepted(kind: ChatAttachmentKind)
    /// The file may not be attached, and this is the reason.
    case refused(reason: String)
}

public enum MacAttachmentRules {
    /// Judges one file.
    ///
    /// A file the chat cannot carry is refused in words the person can act
    /// on,  the same way the harness refuses one.
    public static func assess(_ candidate: MacAttachmentCandidate) -> MacAttachmentAssessment {
        let name = candidate.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            return .refused(reason: "This file has no name.")
        }
        let mime = ChatAttachments.normalizeMIME(candidate.mime)
        guard ChatAttachments.isAllowedMIME(mime) else {
            return .refused(reason: "\(name) is not a type this chat can send.")
        }
        guard candidate.byteCount > 0 else {
            return .refused(reason: "\(name) is empty.")
        }
        let ceiling = ChatAttachments.maxBytes(forMIME: mime)
        guard candidate.byteCount <= ceiling else {
            let megabytes = ceiling / (1_024 * 1_024)
            return .refused(reason: "\(name) is larger than \(megabytes) MB.")
        }
        return .accepted(kind: ChatAttachments.isImageMIME(mime) ? .image : .file)
    }

    /// The content type of a file, read from its bytes first and its name
    /// second,  so a renamed picture is still a picture and a file with no
    /// name extension still travels as the ordinary kind of file.
    /// The largest file of this name the chat can carry, judged from the
    /// name alone.
    ///
    /// The content type is normally read from the bytes, but a file that is
    /// too large for the chat must be refused without reading it, so the
    /// ceiling is decided from the name first.  A name that names an image
    /// is an image whatever the bytes hold, because the type falls back to
    /// the name when the bytes are not a picture.
    public static func ceiling(forName name: String) -> Int {
        let mime = ChatAttachments.mime(forExtension: (name as NSString).pathExtension)
        return ChatAttachments.maxBytes(forMIME: mime)
    }

    public static func mime(forName name: String, bytes: Data) -> String {
        if let sniffed = ChatAttachments.sniffImageMIME(bytes) { return sniffed }
        let ext = (name as NSString).pathExtension
        return ChatAttachments.mime(forExtension: ext)
    }
}
