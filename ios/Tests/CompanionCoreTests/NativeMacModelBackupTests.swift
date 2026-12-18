import XCTest
@testable import CompanionCore

final class NativeMacModelBackupTests: XCTestCase {
    func testChoicesUseOnlyPlainSavedCodexSlotsInOrder() throws {
        let bot = try fixture()
        let choices = NativeMacModelBackup.choices(for: bot, threadID: bot.threadId)

        XCTAssertEqual(choices.map(\.model), ["gpt-6-sol", "gpt-5.4-mini"])
        XCTAssertEqual(choices.map(\.primaryModel), ["gpt-6-luna", "gpt-6-luna"])
        XCTAssertEqual(choices.map(\.botID), [bot.id, bot.id])
        XCTAssertEqual(choices.map(\.threadID), [bot.threadId, bot.threadId])
    }

    func testChoiceCanNameLunaExactlyWhenSolIsPrimary() throws {
        var bot = try fixture()
        bot.modelSelection = ModelSelection(instanceId: "codex", model: "gpt-6-sol", fallbacks: [
            ModelSelection(instanceId: "codex", model: "gpt-6-luna")
        ])
        let choice = try XCTUnwrap(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).first)

        XCTAssertEqual(choice.primaryModel, "gpt-6-sol")
        XCTAssertEqual(choice.model, "gpt-6-luna")
    }

    func testSameModelAmbiguousAndUnsupportedSlotsAreExcluded() throws {
        var bot = try fixture()
        let valid = ModelSelection(instanceId: "codex", model: "gpt-5.4-mini")
        bot.modelSelection.fallbacks = [
            valid,
            ModelSelection(instanceId: "codex", model: bot.modelSelection.model),
            ModelSelection(instanceId: "codex", model: "gpt-5.3-codex"),
            ModelSelection(instanceId: "codex", model: "gpt-5.3-codex", effort: "high"),
            ModelSelection(instanceId: "codex", model: "gpt-5.2", effort: "low"),
            ModelSelection(instanceId: "codex", model: "gpt-5.1", contextCap: 10_000),
            ModelSelection(instanceId: "codex", model: "gpt-5", maxOutputTokens: 1_000),
            ModelSelection(instanceId: "codex", model: "gpt-5-nano", fallbacks: []),
            ModelSelection(instanceId: "codex", model: "latest-mini"),
            ModelSelection(instanceId: "codex", model: "gpt-5.5", latest: "mini"),
            ModelSelection(instanceId: "codex", model: "default"),
            ModelSelection(instanceId: "codex", model: "gpt-5.5-latest"),
            ModelSelection(instanceId: "codex", model: "gpt-5.5\n"),
            ModelSelection(instanceId: "codex", model: "gpt-５.５"),
            ModelSelection(instanceId: "codex", model: "--model"),
            ModelSelection(instanceId: "Codex", model: "gpt-5.5"),
            ModelSelection(instanceId: "claude", model: "gpt-5.5")
        ]
        XCTAssertEqual(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).map(\.model), [valid.model])
    }

    func testPrimaryMustBeConcreteAndUnmodified() throws {
        let bot = try fixture()
        let savedFallbacks = bot.modelSelection.fallbacks
        let invalidPrimaries = [
            ModelSelection(instanceId: "codex", model: "latest-codex"),
            ModelSelection(instanceId: "codex", model: "gpt-6-luna", latest: "codex"),
            ModelSelection(instanceId: "codex", model: "gpt-6-luna", effort: ""),
            ModelSelection(instanceId: "codex", model: "gpt-6-luna", contextCap: 1),
            ModelSelection(instanceId: "codex", model: "gpt-6-luna", maxOutputTokens: 1),
            ModelSelection(instanceId: "codex:other", model: "gpt-6-luna")
        ]
        for invalid in invalidPrimaries {
            var changed = bot
            changed.modelSelection = invalid
            changed.modelSelection.fallbacks = savedFallbacks
            XCTAssertTrue(NativeMacModelBackup.choices(for: changed, threadID: bot.threadId).isEmpty)
        }
    }

    func testModelByteLengthAndCandidateCountAreBounded() throws {
        var bot = try fixture()
        let longestModel = String(repeating: "m", count: 256)
        let validModels = [longestModel] + (0..<MacModelSettings.maximumFallbacks).map { "model-\($0)" }
        bot.modelSelection.fallbacks = [ModelSelection(instanceId: "codex", model: longestModel + "m")]
            + validModels.map { ModelSelection(instanceId: "codex", model: $0) }
        XCTAssertEqual(
            NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).map(\.model),
            Array(validModels.prefix(MacModelSettings.maximumFallbacks))
        )

        bot.modelSelection.model = longestModel + "m"
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).isEmpty)
    }

    func testOnlyVisibleUnmodifiedMainThreadOffersChoices() throws {
        var bot = try fixture()
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: "side-thread").isEmpty)

        bot.hidden = true
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).isEmpty)
        bot.hidden = false
        bot.off = true
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).isEmpty)
        bot.off = false

        let task = try XCTUnwrap(bot.tasks?.first)
        bot.tasks = [task, task]
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).isEmpty)
        bot.tasks = [task]
        bot.tasks?[0].archivedAt = 101
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).isEmpty)
        bot.tasks?[0].archivedAt = nil
        bot.tasks?[0].modelSelection = bot.modelSelection
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).isEmpty)
    }

    func testEqualityBindsIdentityAndCompleteOrderedChainByteForByte() throws {
        let bot = try fixture()
        let choice = try XCTUnwrap(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).first)
        XCTAssertTrue(NativeMacModelBackup.choices(for: bot, threadID: bot.threadId).contains(choice))

        var changed = bot
        changed.id = "bot-Cafe\u{301}"
        XCTAssertEqual(changed.id, bot.id)
        XCTAssertFalse(NativeMacModelBackup.choices(for: changed, threadID: changed.threadId).contains(choice))

        changed = bot
        changed.threadId = "thread-Cafe\u{301}"
        XCTAssertEqual(changed.threadId, bot.threadId)
        XCTAssertTrue(NativeMacModelBackup.choices(for: changed, threadID: bot.threadId).isEmpty)
        XCTAssertFalse(NativeMacModelBackup.choices(for: changed, threadID: changed.threadId).contains(choice))

        changed = bot
        changed.modelSelection.fallbacks?.reverse()
        XCTAssertFalse(NativeMacModelBackup.choices(for: changed, threadID: changed.threadId).contains(choice))

        changed = bot
        changed.modelSelection.fallbacks?[1].model = "Cafe\u{301}"
        XCTAssertEqual(changed.modelSelection, bot.modelSelection)
        XCTAssertFalse(NativeMacModelBackup.choices(for: changed, threadID: changed.threadId).contains(choice))
    }

    private func fixture() throws -> Bot {
        let json = """
        {
            "id": "bot-Café", "threadId": "thread-Café",
            "name": "Research", "title": "Research", "description": "",
            "notifications": true, "color": "#000000", "unread": false, "createdAt": 100,
            "modelSelection": {
                "instanceId": "codex", "model": "gpt-6-luna", "fallbacks": [
                    { "instanceId": "codex", "model": "gpt-6-sol" },
                    { "instanceId": "claude", "model": "Café" },
                    { "instanceId": "codex", "model": "gpt-5.4-mini" }
                ]
            },
            "tasks": [
                { "threadId": "thread-Café", "title": "Research", "createdAt": 100 },
                { "threadId": "side-thread", "title": "Side Thread", "createdAt": 100 }
            ]
        }
        """
        return try JSONDecoder().decode(Bot.self, from: Data(json.utf8))
    }
}
