#if os(macOS)
import Foundation

/// The YAML the playbook's frontmatter is written in (BF-2730).
///
/// The harness writes the frontmatter with a YAML library, and its own
/// importer reads the frontmatter back with one.  A reader has to see the
/// same values in the same shape, so this emitter follows that library's
/// rules:  the block layout it writes, the block literal it writes for a
/// value with line breaks, and the quoting it applies to every value a
/// plain scalar would read back as something else.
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
                case let .string(text):
                    var out = renderedLines(renderString(text, indent: indent + 2))
                    if !out.isEmpty { out[0] = pad + "- " + out[0] }
                    return out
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
                // the way the library writes it, and its lines follow the
                // key's own line.
                var out = renderedLines(renderString(text, indent: indent + 2))
                if !out.isEmpty { out[0] = "\(pad)\(key): " + out[0] }
                return out
            case .int, .double, .bool:
                return ["\(pad)\(key): \(scalarText(value))"]
            default:
                return ["\(pad)\(key):"] + lines(value, indent: indent + 2)
            }
        }
    }

    /// A rendered value's lines, the empty ones kept.
    private static func renderedLines(_ text: String) -> [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private static func scalarText(_ node: Node) -> String {
        switch node {
        case let .string(value): return value
        case let .int(value): return String(value)
        case let .double(value): return numberText(value)
        case let .bool(value): return value ? "true" : "false"
        case .list, .map: return stringify(node)
        }
    }

    /// A number as the library writes it:  a whole number without a
    /// fractional part.
    private static func numberText(_ value: Double) -> String {
        if value == value.rounded(), value.magnitude < 9_007_199_254_740_992 {
            return String(Int64(value))
        }
        return String(value)
    }

    // MARK: - A string

    /// A string as the library writes it.
    ///
    /// A value with line breaks is written as a block literal;  a value that
    /// plain text would read back as a number, a word or a marker is
    /// written in quotes;  everything else is written as it stands.
    static func renderString(_ value: String, indent: Int) -> String {
        // A control character cannot be written as plain text.
        if hasControlCharacter(value) { return doubleQuoted(value, indent: indent) }
        if disallowedAsPlain(value) {
            if value.contains("\n"), let block = blockLiteral(value, indent: indent) { return block }
            return quoted(value, indent: indent)
        }
        if value.contains("\n"), let block = blockLiteral(value, indent: indent) { return block }
        if readsAsAnotherType(value) { return quoted(value, indent: indent) }
        return value
    }

    /// Whether the library would refuse to write the value as plain text.
    ///
    /// Plain text cannot start with a marker, cannot end with a space or a
    /// colon, and cannot hold a comment mark, a line break followed by
    /// white space, or white space followed by a line break.
    private static func disallowedAsPlain(_ value: String) -> Bool {
        let characters = Array(value)
        if let first = characters.first, plainIndicators.contains(first) { return true }
        // A value that is only "?" or "-" reads as a marker on its own.
        if value == "?" || value == "-" { return true }
        // "?" or "-" followed by white space starts a marker.
        if let first = characters.first, first == "?" || first == "-" {
            if characters.count > 1, characters[1] == " " || characters[1] == "\t" { return true }
        }
        for index in 0..<(max(characters.count - 1, 0)) {
            let character = characters[index]
            let next = characters[index + 1]
            // A line break or a colon followed by white space reads as a
            // key, or as an empty value.
            if character == "\n" || character == ":" {
                if next == " " || next == "\t" { return true }
            }
            // White space before a line break would be lost.
            if character == " " || character == "\t", next == "\n" { return true }
            // A comment mark after white space starts a comment.
            if character == "\n" || character == "\t" || character == " ", next == "#" { return true }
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
        // YAML 1.2 core: only these four words and a number read as another
        // type, so `yes` and `no` stay plain text.
        if ["true", "false", "null", "~"].contains(value) { return true }
        return looksNumeric(value)
    }

    /// Whether a string reads as a number in YAML 1.2 core.
    private static func looksNumeric(_ value: String) -> Bool {
        var text = value
        if text.hasPrefix("+") || text.hasPrefix("-") { text.removeFirst() }
        if text.hasPrefix("0x") || text.hasPrefix("0X") {
            return text.dropFirst(2).allSatisfy { $0.isHexDigit }
        }
        if text.hasPrefix("0o") || text.hasPrefix("0O") {
            return text.dropFirst(2).allSatisfy { $0.isNumber && $0 != "8" && $0 != "9" }
        }
        if text.hasPrefix("0b") || text.hasPrefix("0B") {
            return text.dropFirst(2).allSatisfy { $0 == "0" || $0 == "1" }
        }
        let parts = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        for (index, part) in parts.enumerated() {
            if part.isEmpty { return false }
            let body = part.split(separator: "e", maxSplits: 1, omittingEmptySubsequences: false)
            if body.count == 2 {
                let mantissa = body[0]
                let exponent = body[1]
                guard !mantissa.isEmpty, !exponent.isEmpty else { return false }
                var digits = exponent
                if digits.hasPrefix("+") || digits.hasPrefix("-") { digits = digits.dropFirst() }
                guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber }) else { return false }
                guard mantissa.allSatisfy({ $0.isNumber || $0 == "." }) else { return false }
            } else {
                guard part.allSatisfy({ $0.isNumber }) else { return false }
            }
        }
        return true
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
