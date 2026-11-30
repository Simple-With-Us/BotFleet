#if os(macOS)
import Foundation

/// The YAML the playbook's frontmatter is written in (BF-2730).
///
/// The harness writes the frontmatter with a YAML library, and its own
/// importer reads the frontmatter back with one.  A reader has to see the
/// same values in the same shape, so the emitter keeps the package's key
/// order, writes the block layout the library writes (a nested map or list
/// on its own lines, a sequence item's first key after the dash), and quotes
/// everything a plain scalar would read back differently.
public enum MacPackageYAML {
    /// One value in the document, with its place in the order kept.
    public indirect enum Node {
        case string(String)
        case int(Int)
        case double(Double)
        case bool(Bool)
        case list([Node])
        case map([(String, Node)])
    }

    /// The document as text, without the frontmatter fences.
    public static func stringify(_ node: Node) -> String {
        lines(node, indent: 0).joined(separator: "\n")
    }

    /// The document's lines, each already indented.
    private static func lines(_ node: Node, indent: Int) -> [String] {
        let pad = String(repeating: " ", count: indent)
        switch node {
        case .string, .int, .double, .bool:
            return [pad + scalarText(node)]
        case let .list(items):
            return items.flatMap { item -> [String] in
                switch item {
                case let .map(pairs):
                    guard !pairs.isEmpty else { return [pad + "- {}"] }
                    var out: [String] = []
                    let itemLines = mapLines(pairs, indent: indent + 2)
                    if let first = itemLines.first {
                        // The item's first key sits after the dash.
                        out.append(pad + "- " + first.dropFirst(indent + 2))
                        out.append(contentsOf: itemLines.dropFirst())
                    }
                    return out
                case .list:
                    return [pad + "-"] + lines(item, indent: indent + 2)
                default:
                    return [pad + "- " + scalarText(item)]
                }
            }
        case let .map(pairs):
            return mapLines(pairs, indent: indent)
        }
    }

    /// A map's lines:  each key with its value, and a nested map or list on
    /// the lines below it.
    private static func mapLines(_ pairs: [(String, Node)], indent: Int) -> [String] {
        let pad = String(repeating: " ", count: indent)
        guard !pairs.isEmpty else { return [pad + "{}"] }
        return pairs.flatMap { key, value -> [String] in
            switch value {
            case let .list(items) where items.isEmpty:
                return ["\(pad)\(key): []"]
            case let .map(entries) where entries.isEmpty:
                return ["\(pad)\(key): {}"]
            case let .string(text):
                // A value with line breaks is written as a block literal,
                // the way the library writes it.
                if let block = blockLiteral(text, indent: indent + 2) {
                    return ["\(pad)\(key): \(block.header)"] + block.lines
                }
                return ["\(pad)\(key): \(scalar(text))"]
            case .int, .double, .bool:
                return ["\(pad)\(key): \(scalarText(value))"]
            default:
                return ["\(pad)\(key):"] + lines(value, indent: indent + 2)
            }
        }
    }

    private static func scalarText(_ node: Node) -> String {
        switch node {
        case let .string(value): return scalar(value)
        case let .int(value): return String(value)
        case let .double(value): return String(value)
        case let .bool(value): return value ? "true" : "false"
        case .list, .map: return stringify(node)
        }
    }

    /// A string as YAML reads it back.
    ///
    /// Plain text is used where YAML reads it as the same string;  anything
    /// else is written in double quotes with its escapes, which every YAML
    /// reader accepts.
    static func scalar(_ value: String) -> String {
        if needsQuoting(value) {
            return "\"\(escape(value))\""
        }
        return value
    }

    /// The block literal for a value with line breaks, when one can hold it.
    ///
    /// A line with trailing spaces cannot be written as a block literal (the
    /// spaces would be lost), so such a value is quoted instead.
    static func blockLiteral(_ value: String, indent: Int) -> (header: String, lines: [String])? {
        guard value.contains("\n") else { return nil }
        let pad = String(repeating: " ", count: indent)
        let body = value.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard !body.contains(where: { $0.hasSuffix(" ") }) else { return nil }
        // The chomping mark says what happens to the line breaks at the end:
        // `-` strips them, none keeps one, `+` keeps all of them.
        let header: String
        if value.hasSuffix("\n\n") {
            header = "|+"
        } else if value.hasSuffix("\n") {
            header = "|"
        } else {
            header = "|-"
        }
        var lines = body.map { pad + $0 }
        if header == "|" {
            // The last line is the one the final line break belongs to.
            lines.removeLast()
        }
        return (header, lines)
    }

    private static func needsQuoting(_ value: String) -> Bool {
        if value.isEmpty { return true }
        if value != value.trimmingCharacters(in: .whitespacesAndNewlines) { return true }
        if value.contains("\n") { return true }
        // A plain scalar cannot start with an indicator.  Some of them only
        // matter when a space follows, which is how the library reads them.
        let alwaysIndicators = ["[", "]", "{", "}", ",", "&", "*", "!", "|", ">", "'", "\"", "%", "@", "`"]
        if let first = value.first, alwaysIndicators.contains(String(first)) { return true }
        let spacedIndicators = ["-", "?", ":"]
        if let first = value.first, spacedIndicators.contains(String(first)) {
            let rest = value.dropFirst()
            if rest.isEmpty || rest.first == " " { return true }
        }
        if value.hasPrefix("#") { return true }
        if value.contains(": ") || value.contains(" #") || value.hasSuffix(":") { return true }
        if looksLikeAnotherType(value) { return true }
        return false
    }

    private static func looksLikeAnotherType(_ value: String) -> Bool {
        let lowered = value.lowercased()
        if ["true", "false", "yes", "no", "on", "off", "null", "~"].contains(lowered) { return true }
        if Double(value) != nil { return true }
        return false
    }

    private static func escape(_ value: String) -> String {
        var out = ""
        for character in value.unicodeScalars {
            switch character {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if character.value < 0x20 {
                    out += String(format: "\\u%04X", character.value)
                } else {
                    out.unicodeScalars.append(character)
                }
            }
        }
        return out
    }
}
#endif
