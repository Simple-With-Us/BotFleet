// The YAML the harness's own library writes (BF-2730).
#if os(macOS)
import XCTest
@testable import CompanionCore

final class MacPackageYAMLTests: XCTestCase {
    /// The values the fixture holds, in the fixture's order.
    private let values: [String] = [
        // Plain text stays plain.
        "yes", "no", "on", "off", "y", "n", "a b", "a-b", "a,b", "it's", "1_000", "0b101",
        "---", "...", "a/b", "a.b", "a_b", "a!b", "a?b", "a'b", "a\"b",
        // A value that reads as another type is quoted.
        "3", "007", "-7", "+5", "3.5", ".5", "3.", "1e3", "1.5e-3", "0x1A", "0o17",
        "true", "True", "TRUE", "false", "False", "FALSE", "null", "Null", "NULL", "~", "",
        ".inf", ".nan", "y", "N",
        // A value that plain text cannot carry is quoted.
        "#hash", "*star", "&amp", "!bang", "|pipe", ">gt", "'quote", "\"double", "%pct",
        "@at", "`tick", "[br]", "{br}", "- dash", "? q", "?", "-", "a: b", "a:", "a #b",
        "a ", " leading", "trailing ", "a\nb", "a\n", "a\n\n", "a\nb \nc", " lead\nline",
        "a\n \nb", "\n\nabc", "a\n#b", "a\n b", "a \nb", "\"quoted\"", "he said \"hi\" it's",
        "a\tb", "a\u{01}b",
        "A long description that runs on and on and on so that the quoted form is longer than the library's folding threshold, and it ends with a line break and a space\n ",
    ]

    /// The emitter writes the same document the harness's own YAML library
    /// writes, byte for byte.
    ///
    /// `server/bot-package.ts` writes the frontmatter with that library;  a
    /// reader cannot tell which route wrote the file, so this checks the
    /// two against each other over a spread of values:  plain text, values
    /// that read as another type, values plain text cannot carry, values
    /// with line breaks, and a long value the library folds.
    func testTheEmitterWritesTheHarnesssOwnYaml() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "yaml-harness-scalars", withExtension: "yaml", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "yaml-harness-scalars", withExtension: "yaml")
        )
        let expected = try String(contentsOf: url, encoding: .utf8)
        let document = MacPackageYAML.Node.map(
            values.enumerated().map { index, value in
                ("value-\(String(format: "%02d", index))", .string(value))
            }
        )
        // The library ends the document with a line break.
        XCTAssertEqual(MacPackageYAML.stringify(document) + "\n", expected)
    }

    /// A value with line breaks is written as a block literal, the way the
    /// library writes it.
    func testAMultiLineValueIsABlockLiteral() {
        let yaml = MacPackageYAML.stringify(.map([("key", .string("a\nb"))]))
        XCTAssertEqual(yaml, "key: |-\n  a\n  b")
    }

    /// A value that ends with a line break and then spaces cannot be a
    /// block literal, so the library writes it in quotes.
    func testAValueThatEndsWithSpacesIsQuoted() {
        let yaml = MacPackageYAML.stringify(.map([("key", .string("a\n "))]))
        XCTAssertEqual(yaml, "key: \"a\\n \"")
    }

    /// A value whose first line starts with a space carries the indent
    /// indicator, so a reader measures the block the same way.
    func testALeadingSpaceCarriesTheIndentIndicator() {
        let yaml = MacPackageYAML.stringify(.map([("key", .string(" lead\nline"))]))
        XCTAssertEqual(yaml, "key: |2-\n   lead\n  line")
    }

    /// A value that reads as another type is written in quotes.
    func testAValueThatReadsAsAnotherTypeIsQuoted() {
        XCTAssertEqual(MacPackageYAML.stringify(.map([("key", .string("3"))])), "key: \"3\"")
        XCTAssertEqual(MacPackageYAML.stringify(.map([("key", .string("yes"))])), "key: yes")
        XCTAssertEqual(MacPackageYAML.stringify(.map([("key", .string("null"))])), "key: \"null\"")
    }
}
#endif
