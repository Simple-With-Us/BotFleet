// Which TV-Face a running tool wears.
//
// src/lib/mascot.ts ACTIVITY_FACE_RULES is the same list in the same order.
// mascot.test.ts fails if the two drift, so a shell step looks like a shell
// step on the phone and on the Mac.

import Foundation

public enum ActivityFace {
    /// First match wins. The first token of the tool name is compared, lowercased.
    public static let rules: [(state: String, words: [String])] = [
        ("computer", ["bash", "shell", "terminal", "computer", "ssh"]),
        ("git", ["git", "gh", "commit"]),
        ("searching", ["read", "grep", "glob", "search", "websearch", "webfetch", "fetch", "ls", "list_dir", "listdir"]),
        ("writing", ["edit", "write", "strreplace", "str_replace", "multiedit", "multi_edit", "applypatch", "apply_patch", "patch"]),
        ("memory", ["memory", "recall"]),
        ("webhook", ["webhook"]),
        ("speaking", ["speak", "say", "tts", "speech"]),
        ("fleet", ["delegated", "handed", "messaged", "task", "agent"]),
    ]

    /// The face for a tool that is still running. An empty name is the generic tools face.
    public static func stateName(forToolName name: String) -> String {
        let token = firstToken(name)
        if token.isEmpty { return "tools" }
        for rule in rules {
            if rule.words.contains(token) { return rule.state }
        }
        return "tools"
    }

    /// Nil when this message should not change the face.
    /// A failed step is alerting. A step that is still running maps through
    /// `rules`. A finished successful step returns nil so the role face comes back.
    public static func liveStateName(kind: String, toolName: String?, ok: Bool?) -> String? {
        guard kind == "activity" else { return nil }
        let name = toolName ?? ""
        if ok == false { return "alerting" }
        if name.lowercased().hasPrefix("error:"), ok != true { return "alerting" }
        if ok == true { return nil }
        return stateName(forToolName: name)
    }

    private static func firstToken(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty { return "" }
        let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == ":" || $0 == "\n" || $0 == "\t" })
        return parts.first.map(String.init) ?? ""
    }
}
