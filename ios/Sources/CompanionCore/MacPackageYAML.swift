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
///
/// One difference is deliberate.  The library writes the control characters
/// and the Unicode line terminators (NEL, LS and PS) as they stand, and a
/// YAML reader that splits on the Unicode line-break set would cut a value
/// in two.  This emitter escapes them instead, because the file is read by
/// other systems' parsers.  Every other value is written exactly as the
/// library writes it.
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
        let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        guard !parts[0].isEmpty, parts[0].allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        if parts.count == 2 {
            // The digits after the point may be none at all.
            return parts[1].allSatisfy { $0.isASCII && $0.isNumber }
        }
        return true
    }

    private static func isDecimalFloat(_ value: String) -> Bool {
        var text = Substring(value)
        if text.hasPrefix("+") || text.hasPrefix("-") { text = text.dropFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let whole = parts[0]
        let fraction = parts[1]
        if whole.isEmpty {
            return !fraction.isEmpty && fraction.allSatisfy { $0.isASCII && $0.isNumber }
        }
        guard whole.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return fraction.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Whether the value holds a character that plain text cannot carry.
    ///
    /// The C0 and C1 controls are here, and so are the Unicode line
    /// terminators (NEL, LS and PS):  a YAML reader that splits on the
    /// Unicode line-break set would cut a value in two, and this file is
    /// read by other systems' parsers.
    private static func hasControlCharacter(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x00...0x08, 0x0B...0x1F, 0x7F...0x9F, 0x2028, 0x2029: return true
            default: return false
            }
        }
    }

    // MARK: - The block literal

    /// The block literal the library writes for a value with line breaks.
    ///
    /// The block's own indent is the key's indent plus the library's step.
    /// The value's trailing white space and its leading white space are
    /// held back and written around the body, the way the library writes
    /// them, and a value whose first line starts with a space carries the
    /// indent indicator so a reader measures the block the same way.
    static func blockLiteral(_ value: String, indent: Int) -> String? {
        guard value.contains("\n") else { return nil }
        // A value that ends with a line break and then spaces cannot be a
        // block literal:  the spaces would be lost.
        if endsWithLineBreakThenSpaces(value) { return nil }

        let pad = String(repeating: " ", count: indent)
        var body = value

        // The trailing white space is held back.
        var end = ""
        var endStart = body.count
        while endStart > 0 {
            let character = body[body.index(body.startIndex, offsetBy: endStart - 1)]
            if character == "\n" || character == "\t" || character == " " {
                endStart -= 1
            } else {
                break
            }
        }
        end = String(body.suffix(body.count - endStart))

        // The chomping mark says what happens to the line breaks at the end.
        var chomp = "-"
        if let newline = end.firstIndex(of: "\n") {
            let offset = end.distance(from: end.startIndex, to: newline)
            if body == end || offset != end.count - 1 {
                chomp = "+"
            } else {
                chomp = ""
            }
        }
        if !end.isEmpty {
            body = String(body.dropLast(end.count))
            if end.hasSuffix("\n") { end = String(end.dropLast()) }
            end = indentAfterLineBreaks(end, indent: indent, onlyWhenFollowed: true)
        }

        // The leading white space is held back too.
        var startWithSpace = false
        var startNewline = -1
        var scanned = 0
        var index = body.startIndex
        while index < body.endIndex {
            let character = body[index]
            if character == " " {
                startWithSpace = true
            } else if character == "\n" {
                startNewline = scanned
            } else {
                break
            }
            index = body.index(after: index)
            scanned += 1
        }
        let startLength = startNewline < scanned ? startNewline + 1 : scanned
        var start = String(body.prefix(startLength))
        if !start.isEmpty {
            body = String(body.dropFirst(startLength))
            start = indentAfterLineBreaks(start, indent: indent, onlyWhenFollowed: false)
        }

        let header = (startWithSpace ? "2" : "") + chomp
        body = indentAfterLineBreaks(body, indent: indent, onlyWhenFollowed: false)
        return "|" + header + "\n" + pad + start + body + end
    }

    /// Whether the value ends with a line break and then spaces.
    private static func endsWithLineBreakThenSpaces(_ value: String) -> Bool {
        var index = value.endIndex
        var spaces = 0
        while index > value.startIndex {
            let previous = value.index(before: index)
            let character = value[previous]
            if character == " " || character == "\t" {
                spaces += 1
                index = previous
                continue
            }
            if character == "\n" { return spaces > 0 }
            return false
        }
        return false
    }

    /// The text with the block's indent written after every line break.
    ///
    /// With `onlyWhenFollowed` the indent is written after a run of line
    /// breaks only when something follows it, which is how the trailing
    /// white space is written.
    private static func indentAfterLineBreaks(
        _ text: String,
        indent: Int,
        onlyWhenFollowed: Bool
    ) -> String {
        let pad = String(repeating: " ", count: indent)
        var out = ""
        var index = text.startIndex
        while index < text.endIndex {
            if text[index] == "\n" {
                var runEnd = index
                while runEnd < text.endIndex, text[runEnd] == "\n" {
                    runEnd = text.index(after: runEnd)
                }
                out += String(text[index..<runEnd])
                if !onlyWhenFollowed || runEnd < text.endIndex { out += pad }
                index = runEnd
            } else {
                out.append(text[index])
                index = text.index(after: index)
            }
        }
        return out
    }

    // MARK: - Quoted text

    /// A value in quotes.
    ///
    /// A value with a double quote and no single quote is written in single
    /// quotes, unless it holds white space around a line break, which a
    /// single-quoted scalar cannot carry.
    private static func quoted(_ value: String, indent: Int) -> String {
        let hasDouble = value.contains("\"")
        let hasSingle = value.contains("'")
        if hasDouble && !hasSingle {
            if hasWhiteSpaceAroundLineBreak(value) { return doubleQuoted(value, indent: indent) }
            let escaped = value.replacingOccurrences(of: "'", with: "''")
            return "'" + indentAfterLineBreaks(escaped, indent: indent, onlyWhenFollowed: false) + "'"
        }
        return doubleQuoted(value, indent: indent)
    }

    /// Whether the value holds white space right before or after a line
    /// break.
    private static func hasWhiteSpaceAroundLineBreak(_ value: String) -> Bool {
        let characters = Array(value)
        for index in 0..<(max(characters.count - 1, 0)) {
            let character = characters[index]
            let next = characters[index + 1]
            if (character == " " || character == "\t") && next == "\n" { return true }
            if character == "\n" && (next == " " || next == "\t") { return true }
        }
        return false
    }

    /// A value in double quotes.
    ///
    /// The escapes are the ones JSON writes, with the space before a line
    /// break escaped as well, and a long value with line breaks folded
    /// across lines the way the library folds it.
    private static func doubleQuoted(_ value: String, indent: Int) -> String {
        let json = Array(jsonText(value))
        let pad = String(repeating: " ", count: indent)
        var out = ""
        var start = 0
        var index = 0
        while index < json.count {
            let character = json[index]
            // A space before a line break would be folded away.
            if character == " ",
               index + 1 < json.count, json[index + 1] == "\\",
               index + 2 < json.count, json[index + 2] == "n" {
                out += String(json[start..<index]) + "\\ "
                index += 1
                start = index
            }
            if character == "\\" {
                let escape = index + 1
                if escape >= json.count { break }
                switch json[escape] {
                case "u":
                    out += String(json[start..<index])
                    let codeStart = index + 2
                    let codeEnd = min(codeStart + 4, json.count)
                    let code = String(json[codeStart..<codeEnd])
                    out += unicodeEscape(code, json: json, at: index)
                    index += 5
                    start = index + 1
                case "n":
                    if escape + 1 < json.count, json[escape + 1] == "\"", json.count < 40 {
                        index += 1
                    } else if json.count >= 40 {
                        // The line break is folded across lines.
                        out += String(json[start..<index]) + "\n\n"
                        var scan = index
                        while scan + 2 < json.count, json[scan + 2] == "\\",
                              scan + 3 < json.count, json[scan + 3] == "n",
                              !(scan + 4 < json.count && json[scan + 4] == "\"") {
                            out += "\n"
                            scan += 2
                        }
                        out += pad
                        if scan + 2 < json.count, json[scan + 2] == " " { out += "\\" }
                        index = scan + 1
                        start = index + 1
                    } else {
                        index += 1
                    }
                default:
                    index += 1
                }
            }
            index += 1
        }
        out += String(json[start...])
        return out
    }

    /// The escape the library writes for a `\u` sequence.
    private static func unicodeEscape(_ code: String, json: [Character], at index: Int) -> String {
        switch code {
        case "0000": return "\\0"
        case "0007": return "\\a"
        case "000b": return "\\v"
        case "001b": return "\\e"
        case "0085": return "\\N"
        case "00a0": return "_"
        case "2028": return "\\L"
        case "2029": return "\\P"
        default:
            if code.hasPrefix("00") { return "\\x" + String(code.dropFirst(2)) }
            let end = min(index + 6, json.count)
            return String(json[index..<end])
        }
    }

    /// A value as JSON writes it, with the control characters and the
    /// Unicode line terminators escaped as well.
    ///
    /// JSON leaves those characters alone, but a YAML reader that splits on
    /// the Unicode line-break set would cut the value in two, and this
    /// file is read by other systems' parsers.
    private static func jsonText(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x08: out += "\\b"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0C: out += "\\f"
            case 0x0D: out += "\\r"
            default:
                if scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
                    || scalar.value == 0x2028 || scalar.value == 0x2029 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}
#endif
