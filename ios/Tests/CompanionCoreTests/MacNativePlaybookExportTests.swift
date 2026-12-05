// The playbook a Mac with no harness exports (BF-2730).
#if os(macOS)
import XCTest
@testable import CompanionCore

final class MacNativePlaybookExportTests: XCTestCase {
    private func bot(
        id: String = "private-id",
        name: String = "Lead",
        title: String = "Chief",
        description: String = "Coordinates",
        color: String = "purple",
        hidden: Bool = false,
        chiefOfStaff: Bool = true,
        createdAt: Double = 1,
        playbooks: [MacNativePlaybookExport.Playbook] = [],
        requiredApps: [MacNativePlaybookExport.RequiredApp] = []
    ) -> MacNativePlaybookExport.Bot {
        MacNativePlaybookExport.Bot(
            id: id,
            name: name,
            title: title,
            description: description,
            color: color,
            mascotExpression: nil,
            hidden: hidden,
            chiefOfStaff: chiefOfStaff,
            createdAt: createdAt,
            playbooks: playbooks,
            requiredApps: requiredApps
        )
    }

    private func routine(
        id: String = "private-routine-id",
        name: String = "Release check",
        botId: String = "private-id",
        runOn: String = "bot",
        timeZone: String? = "America/Chicago",
        zoneSource: String? = "stored"
    ) -> Routine {
        Routine(
            id: id,
            name: name,
            prompt: "Verify release readiness.",
            botId: botId,
            runOn: runOn,
            enabled: true,
            schedule: RoutineSchedule(
                type: .daily,
                at: nil,
                time: "09:00",
                weekdays: [1],
                timeZone: timeZone
            ),
            scheduleTimeZoneSource: zoneSource,
            durationMinutes: 30,
            nextRunAt: 123,
            createdAt: 1,
            updatedAt: 1
        )
    }

    // MARK: - The file

    func testThePlaybookKeepsTheTeamShapeAndDropsRuntimeAuthority() throws {
        let playbook = try MacNativePlaybookExport.document(
            name: "Launch Crew",
            authorName: "Mira",
            bots: [bot(requiredApps: [
                MacNativePlaybookExport.RequiredApp(
                    slug: "github", label: "GitHub", reason: "Read repositories.", optional: true
                ),
            ])],
            routines: [
                routine(),
                routine(
                    id: "legacy-routine-id",
                    name: "Legacy local check",
                    timeZone: "Europe/Athens",
                    zoneSource: "host"
                ),
            ]
        )
        XCTAssertEqual(playbook.name, "Launch Crew")
        XCTAssertEqual(playbook.members, 1)
        // The chief of staff is named by its portable key, not its id.
        XCTAssertTrue(playbook.markdown.contains("chiefOfStaff: lead"), playbook.markdown)
        // A connected app is kept as setup intent.
        XCTAssertTrue(playbook.markdown.contains("slug: github"), playbook.markdown)
        // Every routine starts paused.
        XCTAssertEqual(playbook.markdown.components(separatedBy: "enabledAfterInstall: false").count - 1, 2)
        // A stored timezone rides along; a host-resolved one does not.
        XCTAssertTrue(playbook.markdown.contains("timeZone: America/Chicago"), playbook.markdown)
        XCTAssertFalse(playbook.markdown.contains("Europe/Athens"), playbook.markdown)
        // Nothing private rides along.
        for secret in ["private-id", "private-routine-id", "nextRunAt", "resumeCursors", "autoApprove"] {
            XCTAssertFalse(playbook.markdown.contains(secret), secret)
        }
    }

    func testThePlaybookHasEverySectionTheHarnesssOwnImporterRequires() throws {
        let playbook = try MacNativePlaybookExport.document(
            name: "Launch Crew",
            authorName: "Mira",
            bots: [bot()],
            routines: []
        )
        for heading in ["## Activation", "## Mission", "## Outcomes", "## Connections", "## Team", "## Chief of Staff", "## Completion rule"] {
            XCTAssertTrue(playbook.markdown.contains(heading), heading)
        }
        XCTAssertTrue(playbook.markdown.hasPrefix("---\n"), playbook.markdown.prefix(40).debugDescription)
        XCTAssertTrue(playbook.markdown.contains("botmrr: 1"), playbook.markdown)
    }

    func testOneIdenticalPlaybookIsSharedByBothBots() throws {
        let shared = MacNativePlaybookExport.Playbook(
            key: "qualify", name: "Qualify", summary: "Check fit",
            triggers: ["qualify lead"], instructions: "Check the lead against the stated criteria."
        )
        let playbook = try MacNativePlaybookExport.document(
            name: "Lead Crew",
            authorName: "Mira",
            bots: [
                bot(id: "one", name: "Scout", chiefOfStaff: false, createdAt: 2, playbooks: [shared]),
                bot(id: "two", name: "Reviewer", chiefOfStaff: false, createdAt: 1, playbooks: [shared]),
            ],
            routines: []
        )
        // One definition, referenced by both agents.
        XCTAssertEqual(playbook.markdown.components(separatedBy: "key: qualify").count - 1, 1)
        XCTAssertEqual(playbook.markdown.components(separatedBy: "**Use these playbooks:** `qualify`").count - 1, 2)
    }

    /// The harness's own file for a playbook two bots share, byte for byte.
    ///
    /// The stored key is not portable, so the file holds the playbook under
    /// the portable key, and the bots that carry the same text point at that
    /// one definition;  the bot that carries other text under the same stored
    /// key gets its own (BF-2734).
    func testTheHarnesssOwnFileForAPlaybookTwoBotsShare() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "playbook-harness-shared", withExtension: "md", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "playbook-harness-shared", withExtension: "md")
        )
        let expected = try String(contentsOf: url, encoding: .utf8)
        let shared = MacNativePlaybookExport.Playbook(
            key: "My Playbook", name: "My Playbook", summary: "Ship",
            triggers: ["ship"], instructions: "Ship it."
        )
        let other = MacNativePlaybookExport.Playbook(
            key: "My Playbook", name: "My Playbook", summary: "Check",
            triggers: ["check"], instructions: "Check it."
        )
        let own = MacNativePlaybookExport.Playbook(
            key: "Review Notes", name: "Review Notes", summary: "Note",
            triggers: ["note"], instructions: "Note it."
        )
        let playbook = try MacNativePlaybookExport.document(
            name: "Ship Crew",
            authorName: "Mira",
            bots: [
                bot(id: "one", name: "Scout", title: "Worker", description: "Works",
                    chiefOfStaff: false, playbooks: [shared]),
                bot(id: "two", name: "Reviewer", title: "Worker", description: "Works",
                    chiefOfStaff: false, playbooks: [other, own]),
                bot(id: "three", name: "Auditor", title: "Worker", description: "Works",
                    chiefOfStaff: false, playbooks: [shared]),
            ],
            routines: []
        )
        XCTAssertEqual(playbook.markdown, expected)
    }

    func testHiddenBotsAreNotExported() throws {
        XCTAssertThrowsError(try MacNativePlaybookExport.document(
            name: "Launch Crew",
            authorName: "Mira",
            bots: [bot(hidden: true)],
            routines: []
        )) { error in
            XCTAssertEqual(error as? MacFileExportError, .noBotsToExport)
        }
    }

    func testABotWithoutAChefStillHasOneNamedInTheBody() throws {
        let playbook = try MacNativePlaybookExport.document(
            name: "Launch Crew",
            authorName: "Mira",
            bots: [bot(chiefOfStaff: false)],
            routines: []
        )
        XCTAssertTrue(playbook.markdown.contains("The Chief of Staff role is `lead`."), playbook.markdown)
    }

    /// The harness's own file for the same fixture, byte for byte.
    ///
    /// `server/package-export.ts` and `server/bot-package.ts` wrote it with
    /// the harness's YAML library;  this checks that the native port writes
    /// the same document, so a reader of the file cannot tell which route
    /// wrote it.
    func testTheNativeFileIsByteForByteTheHarnesssOwn() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "playbook-harness-export", withExtension: "md", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "playbook-harness-export", withExtension: "md")
        )
        let expected = try String(contentsOf: url, encoding: .utf8)
        let playbook = try MacNativePlaybookExport.document(
            name: "Launch Crew",
            authorName: "Mira",
            bots: [bot(playbooks: [
                MacNativePlaybookExport.Playbook(
                    key: "launch", name: "Launch", summary: "Ship", triggers: ["launch plan"],
                    instructions: "Verify the release."
                ),
            ], requiredApps: [
                MacNativePlaybookExport.RequiredApp(
                    slug: "github", label: "GitHub", reason: "Read repositories.", optional: true
                ),
            ])],
            routines: [routine()]
        )
        XCTAssertEqual(playbook.markdown, expected)
    }

    /// The same file, read out of the store the Mac keeps.
    func testTheStoreIsTheSourceOfTheSameFile() async throws {
        let database = try DatabaseService(path: ":memory:")
        let botJSON = """
        {"id":"private-id","threadId":"private-thread","name":"Lead","title":"Chief","description":"Coordinates",
         "notifications":true,"color":"purple","unread":false,
         "modelSelection":{"instanceId":"private-engine","model":"secret-model","effort":"medium"},
         "resumeCursors":{"provider":"secret-session"},"chiefOfStaff":true,
         "installedPackage":{"id":"source","name":"Source","release":"1.0.0",
           "requiredApps":[{"slug":"github","label":"GitHub","reason":"Read repositories.","optional":true}]},
         "playbooks":[{"key":"launch","name":"Launch","summary":"Ship","triggers":["launch plan"],"instructions":"Verify the release."}],
         "createdAt":1}
        """
        try await database.upsertBot(StoredBotRecord(
            id: "private-id", name: "Lead", threadId: "private-thread", createdAt: 1, rawJSON: botJSON
        ))
        let routineJSON = """
        {"id":"private-routine-id","name":"Release check","prompt":"Verify release readiness.",
         "botId":"private-id","runOn":"bot","enabled":true,
         "schedule":{"type":"daily","time":"09:00","weekdays":[1],"timeZone":"America/Chicago"},
         "scheduleTimeZoneSource":"stored","durationMinutes":30,"nextRunAt":123,"createdAt":1,"updatedAt":1}
        """
        try await database.upsertRoutine(StoredRoutineRecord(
            id: "private-routine-id", name: "Release check", botId: "private-id", schedule: "daily",
            enabled: true, createdAt: 1, updatedAt: 1, rawJSON: routineJSON
        ))

        let document = try await MacNativePlaybookExport.playbook(
            database: database,
            teamName: "Launch Crew",
            authorName: "Mira"
        )
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "playbook-harness-export", withExtension: "md", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "playbook-harness-export", withExtension: "md")
        )
        let expected = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(document.markdown, expected)
        XCTAssertEqual(document.name, "Launch Crew")
        XCTAssertEqual(document.members, 1)
    }

    func testTheStoreExportsSharedRoomSetupInHarnessOrder() async throws {
        let database = try DatabaseService(path: ":memory:")
        try await database.upsertBot(StoredBotRecord(
            id: "private-lead", name: "Lead", threadId: "lead-thread", createdAt: 2,
            rawJSON: #"{"name":"Lead","chiefOfStaff":true,"color":"purple"}"#
        ))
        try await database.upsertBot(StoredBotRecord(
            id: "private-reviewer", name: "Reviewer", threadId: "reviewer-thread", createdAt: 1,
            rawJSON: #"{"name":"Reviewer","color":"blue"}"#
        ))
        let withoutRoom = try await MacNativePlaybookExport.playbook(database: database)
        try await database.insertNativeRoom(Room(
            id: "private-room-id", threadId: "private-room-thread",
            name: "Launch Desk", memberIds: ["private-reviewer", "private-lead"],
            defaultResponder: GroupResponder(kind: "member", botId: "private-reviewer"),
            bulletin: "  Post launch notes.\nBring the release checklist.  ",
            unread: false, createdAt: 3_000, cwd: "/private/workspace"
        ))

        let mismatchedRoom = Room(
            id: "legacy-room-id", threadId: "json-thread",
            name: "Excluded Legacy Room", memberIds: ["private-lead"],
            defaultResponder: GroupResponder(kind: "member", botId: "private-lead"),
            bulletin: "", unread: false, createdAt: 4_000
        )
        try await database.upsertRoom(StoredRoomRecord(
            id: mismatchedRoom.id, name: mismatchedRoom.name, threadId: "stored-thread",
            createdAt: 4_000,
            rawJSON: String(decoding: try JSONEncoder().encode(mismatchedRoom), as: UTF8.self)
        ))

        let document = try await MacNativePlaybookExport.playbook(database: database)
        let roomYAML = """
        chiefOfStaff: lead
        rooms:
          - key: launch-desk
            name: Launch Desk
            members:
              - reviewer
              - lead
            bulletin: |-
              Post launch notes.
              Bring the release checklist.
            defaultResponder:
              kind: agent
              agent: reviewer
        ---
        """
        let roomSection = """

        ## Shared rooms

        ### Launch Desk

        **Members:** `reviewer`, `lead`

        **Default responder:** `reviewer`



        Post launch notes.
        Bring the release checklist.

        ## Completion rule
        """
        // Match the harness package's field order and Markdown spacing.
        let expected = withoutRoom.markdown
            .replacingOccurrences(of: "chiefOfStaff: lead\n---", with: roomYAML)
            .replacingOccurrences(of: "\n## Completion rule", with: roomSection)
        XCTAssertEqual(document.members, 2)
        XCTAssertEqual(document.markdown, expected)
    }

    /// The harness's own file for a spread of awkward values, byte for byte.
    ///
    /// A value that reads as another type, a value that starts with an
    /// indicator, a value with a comment mark, a value with line breaks and
    /// a value the schema trims are each written the way the harness's YAML
    /// library writes them.
    func testTheAwkwardValuesAreWrittenTheWayTheHarnessWritesThem() throws {
        let values = ["yes", "no", "on", "off", "true", "false", "null", "~", "3", "3.5", "007",
            " leading space", "trailing space ", "a: b", "a #b", "-dash", "#hash", "quote'single",
            "double\"quote", "tab\tinside", "", "multi\nline", "ends with newline\n",
            "double\n\nnewline", "a\n\nb", "trailing\nspace \ninside", "line\n space",
            "0x1A", "1e3", "- dash", "? q"]
        let bots = values.enumerated().map { index, value in
            MacNativePlaybookExport.Bot(
                id: "b\(index)", name: "Bot \(index)", title: value, description: value,
                color: "purple", mascotExpression: nil, hidden: false, chiefOfStaff: false,
                createdAt: 1, playbooks: [], requiredApps: []
            )
        }
        let document = try MacNativePlaybookExport.document(
            name: "Scalar Crew",
            authorName: "Mira",
            bots: bots,
            routines: []
        )
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "playbook-harness-scalars", withExtension: "md", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "playbook-harness-scalars", withExtension: "md")
        )
        let expected = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(document.markdown, expected)
    }

    // MARK: - The rules

    func testAPortableKeyIsLowerCaseWordsJoinedByHyphens() {
        var used = Set<String>()
        XCTAssertEqual(MacNativePlaybookExport.portableKey("Night Shift Crew", fallback: "x", used: &used), "night-shift-crew")
        XCTAssertEqual(MacNativePlaybookExport.portableKey("Ops & Data", fallback: "x", used: &used), "ops-data")
        XCTAssertEqual(MacNativePlaybookExport.portableKey("Team 24/7", fallback: "x", used: &used), "team-24-7")
        // A name with nothing left takes the fallback.
        XCTAssertEqual(MacNativePlaybookExport.portableKey("!!!", fallback: "bot-1", used: &used), "bot-1")
    }

    func testATakenNameTakesANumberedSuffix() {
        var used = Set<String>()
        XCTAssertEqual(MacNativePlaybookExport.portableKey("Crew", fallback: "x", used: &used), "crew")
        XCTAssertEqual(MacNativePlaybookExport.portableKey("Crew", fallback: "x", used: &used), "crew-2")
        XCTAssertEqual(MacNativePlaybookExport.portableKey("Crew", fallback: "x", used: &used), "crew-3")
    }

    func testANameIsCutAtFortyEightCharacters() {
        var used = Set<String>()
        let key = MacNativePlaybookExport.portableKey(String(repeating: "a", count: 60), fallback: "x", used: &used)
        XCTAssertEqual(key.count, 48)
    }

    func testANativeHexColorBecomesTheNamedColorItIsClosestTo() {
        // The native engine paints with hexes;  the package format holds
        // names, so a hex is mapped to the nearest one.
        XCTAssertEqual(MacNativePlaybookExport.namedColor("purple"), "purple")
        XCTAssertEqual(MacNativePlaybookExport.namedColor("#4f46e5"), "purple")
        XCTAssertEqual(MacNativePlaybookExport.namedColor("#ef4444"), "red")
        XCTAssertEqual(MacNativePlaybookExport.namedColor("#10b981"), "teal")
        // A color the format cannot hold still lands on one it can.
        XCTAssertTrue(MacNativePlaybookExport.colors.contains { $0.name == MacNativePlaybookExport.namedColor("not-a-color") })
    }

    func testTheFrontmatterQuotesWhatYAMLWouldOtherwiseRead() throws {
        let yaml = MacPackageYAML.stringify(.map([
            ("name", .string("Crew: the second one")),
            ("count", .int(3)),
            ("enabled", .bool(false)),
            ("empty", .list([])),
        ]))
        XCTAssertTrue(yaml.contains("name: \"Crew: the second one\""), yaml)
        XCTAssertTrue(yaml.contains("count: 3"), yaml)
        XCTAssertTrue(yaml.contains("enabled: false"), yaml)
        XCTAssertTrue(yaml.contains("empty: []"), yaml)
    }
}
#endif
