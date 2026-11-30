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
        // A value that ends with white space or a colon reads as a key.
        if let last = characters.last {
            if last == "\n" || last == "\t" || last == " " || last == ":" { return true }
        }
        return false
    }

    /// The characters a plain scalar cannot start with.
    private static let plainIndicators: Set<Character> = [
        "\n", "\t", " ", ",", "[", "]", "{", "}", "#", "&", "*", "!", "|", ">", "'", "\"", "%", "@", "`",
    ]

    /// Whether the value would be read back as something other than text.
    ///
    /// These are the core schema's own tests, so a value that looks like
    /// one of them is written in quotes.
    private static func readsAsAnotherType(_ value: String) -> Bool {
        if value.isEmpty || value == "~" || value == "null" || value == "Null" || value == "NULL" {
            return true
        }
        if ["true", "True", "TRUE", "false", "False", "FALSE"].contains(value) { return true }
        if isOctalInteger(value) || isDecimalInteger(value) || isHexInteger(value) { return true }
        if isSpecialFloat(value) || isExponentFloat(value) || isDecimalFloat(value) { return true }
        return false
    }

    private static func isOctalInteger(_ value: String) -> Bool {
        guard value.hasPrefix("0o") else { return false }
        let digits = value.dropFirst(2)
        return !digits.isEmpty && digits.allSatisfy { $0 >= "0" && $0 <= "7" }
    }

    private static func isDecimalInteger(_ value: String) -> Bool {
        var text = Substring(value)
        if text.hasPrefix("+") || text.hasPrefix("-") { text = text.dropFirst() }
        return !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func isHexInteger(_ value: String) -> Bool {
        guard value.hasPrefix("0x") else { return false }
        let digits = value.dropFirst(2)
        return !digits.isEmpty && digits.allSatisfy { $0.isHexDigit && $0.isASCII }
    }

    private static func isSpecialFloat(_ value: String) -> Bool {
        var text = Substring(value)
        if text.hasPrefix("+") || text.hasPrefix("-") { text = text.dropFirst() }
        if text == ".inf" || text == ".Inf" || text == ".INF" { return true }
        return text == ".nan" || text == ".NaN" || text == ".NAN"
    }

    private static func isExponentFloat(_ value: String) -> Bool {
        var text = Substring(value)
        if text.hasPrefix("+") || text.hasPrefix("-") { text = text.dropFirst() }
        guard let exponent = text.firstIndex(where: { $0 == "e" || $0 == "E" }) else { return false }
        let mantissa = text[..<exponent]
        var tail = text[text.index(after: exponent)...]
        if tail.hasPrefix("+") || tail.hasPrefix("-") { tail = tail.dropFirst() }
        guard !tail.isEmpty, tail.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return isFloatMantissa(mantissa)
    }

    /// The mantissa of a number with an exponent:  `.5`, `1.5`, `1.` or
    /// `1`.
    private static func isFloatMantissa(_ mantissa: Substring) -> Bool {
        if mantissa.hasPrefix(".") {
            let digits = mantissa.dropFirst()
            return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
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
