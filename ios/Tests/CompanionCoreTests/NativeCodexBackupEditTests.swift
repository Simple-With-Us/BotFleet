import Foundation
import Testing
@testable import CompanionCore

struct NativeCodexBackupEditTests {
    @Test func roundTripsOrderedBackupsAndRemovesTheStoredKeyOnClear() async throws {
        let database = try DatabaseService(path: ":memory:")
        var bot = try await storeBot(in: database)
        for models in [["backup-a", "backup-b"], ["backup-b", "backup-c", "backup-a"], []] {
            let edit = try #require(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: models))
            try await database.updateDesktopBotProfile(
                id: bot.id, patch: .init(name: "Saved Name", modelSelection: edit.selection), backupEdit: edit
            )

            let record = try #require(try await database.loadBot(id: bot.id))
            let raw = try #require(StoredTranscriptMessage.object(record.rawJSON))
            let model = try #require(raw["modelSelection"] as? [String: Any])
            #expect(record.name == "Saved Name")
            #expect(raw["name"] as? String == "Saved Name")
            #expect(raw["futureSetting"] as? [String: String] == ["nested": "preserved"])
            #expect(model["model"] as? String == "primary")
            #expect(model["instanceId"] as? String == "codex")
            if models.isEmpty {
                #expect(model["fallbacks"] == nil)
            } else {
                let backups = try #require(model["fallbacks"] as? [[String: String]])
                #expect(backups == models.map { ["instanceId": "codex", "model": $0] })
            }

            bot = try JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8))
            #expect(bot.modelSelection == edit.selection)
            #expect(bot.modelSelection.fallbacks?.map(\.model) == (models.isEmpty ? nil : models))
        }
    }

    @Test func primaryAndBackupsCanBeChangedInTheSameEdit() async throws {
        let database = try DatabaseService(path: ":memory:")
        let bot = try await storeBot(in: database)
        let edit = try #require(NativeCodexBackupEdit(
            bot: bot, primaryModel: "new-primary", models: [bot.modelSelection.model]
        ))
        try await database.updateDesktopBotProfile(
            id: bot.id, patch: .init(modelSelection: edit.selection), backupEdit: edit
        )
        let record = try #require(try await database.loadBot(id: bot.id))
        let saved = try JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8))
        #expect(saved.modelSelection.model == "new-primary")
        #expect(saved.modelSelection.fallbacks?.map(\.model) == [bot.modelSelection.model])
    }

    @Test func rejectsMissingOrDisagreeingEditBeforeChangingDisplayFields() async throws {
        let database = try DatabaseService(path: ":memory:")
        let bot = try await storeBot(in: database)
        let edit = try #require(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: ["backup-a"]))
        let other = try #require(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: ["backup-b"]))
        try await expectRejected(in: database, id: bot.id, patch: .init(name: "Rejected", modelSelection: edit.selection))
        try await expectRejected(
            in: database, id: bot.id, patch: .init(name: "Rejected", modelSelection: other.selection), edit: edit
        )
        try await expectRejected(in: database, id: bot.id, patch: .init(name: "Rejected"), edit: edit)
        try await expectRejected(
            in: database, id: bot.id,
            patch: .init(name: "Rejected", modelSelection: edit.selection, autoApprove: true), edit: edit
        )
    }

    @Test(arguments: [
        #"{"instanceId":"codex","model":"new-primary"}"#,
        #"{"instanceId":"codex","model":"primary","fallbacks":[{"instanceId":"codex","model":"other"}]}"#
    ])
    func rejectsEditsBasedOnAStalePrimaryOrChain(replacement: String) async throws {
        let database = try DatabaseService(path: ":memory:")
        let bot = try await storeBot(in: database)
        let edit = try #require(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: ["backup"]))
        _ = try await storeBot(in: database, selection: replacement)
        try await expectRejected(
            in: database, id: bot.id, patch: .init(name: "Rejected", modelSelection: edit.selection), edit: edit
        )
    }

    @Test func rejectsAnEditForAnotherBotOrConversation() async throws {
        let database = try DatabaseService(path: ":memory:")
        let bot = try await storeBot(in: database)
        let other = try await storeBot(in: database, id: "other", threadID: "other-thread")
        let edit = try #require(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: ["backup"]))
        let patch = BotProfilePatch(name: "Rejected", modelSelection: edit.selection)
        try await expectRejected(in: database, id: other.id, patch: patch, edit: edit)

        try await database.upsertThread(.init(id: bot.threadId, title: "Main", botId: other.id))
        try await expectRejected(in: database, id: bot.id, patch: patch, edit: edit)

        _ = try await storeBot(in: database, threadID: "replacement-thread")
        try await expectRejected(in: database, id: bot.id, patch: patch, edit: edit)
    }

    @Test(arguments: [
        #"{"instanceId":"codex","model":"primary","advisorModel":"advisor"}"#,
        #"{"instanceId":"codex","model":"primary","fallbacks":[{"instanceId":"codex","model":"old","advisorModel":"advisor"}]}"#
    ])
    func preservesImportedOptionsThatTheTypedDecoderIgnores(selection: String) async throws {
        let database = try DatabaseService(path: ":memory:")
        let bot = try await storeBot(in: database, selection: selection)
        let edit = try #require(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: ["replacement"]))
        try await expectRejected(
            in: database, id: bot.id, patch: .init(name: "Rejected", modelSelection: edit.selection), edit: edit
        )
    }

    @Test func onlyPlainCodexSelectionsAreEligible() async throws {
        let database = try DatabaseService(path: ":memory:")
        let bot = try await storeBot(in: database)
        let backup = ModelSelection(instanceId: "codex", model: "backup")
        #expect(NativeCodexBackupEdit.canEdit(bot))

        let unsupportedPrimaries: [ModelSelection] = [
            .init(instanceId: "claude", model: "primary"),
            .init(instanceId: "custom-codex", model: "primary"),
            .init(instanceId: "Codex", model: "primary"),
            .init(instanceId: "codex", model: "primary", latest: "class"),
            .init(instanceId: "codex", model: "primary", effort: "high"),
            .init(instanceId: "codex", model: "primary", contextCap: 512),
            .init(instanceId: "codex", model: "primary", maxOutputTokens: 512),
            .init(instanceId: "codex", model: "_invalid"),
        ]
        let unsupportedChains: [[ModelSelection]] = [
            [.init(instanceId: "claude", model: "backup")],
            [.init(instanceId: "codex", model: "backup", latest: "class")],
            [.init(instanceId: "codex", model: "backup", effort: "low")],
            [.init(instanceId: "codex", model: "outer", fallbacks: [backup])],
            [.init(instanceId: "codex", model: "primary")],
            [backup, backup],
            (1...4).map { .init(instanceId: "codex", model: "backup-\($0)") },
        ]
        for selection in unsupportedPrimaries + unsupportedChains.map({
            ModelSelection(instanceId: "codex", model: "primary", fallbacks: $0)
        }) {
            var unsupported = bot
            unsupported.modelSelection = selection
            #expect(!NativeCodexBackupEdit.canEdit(unsupported), "\(selection)")
            #expect(NativeCodexBackupEdit(bot: unsupported, primaryModel: "primary", models: []) == nil, "\(selection)")
        }
    }

    @Test func validatesDraftModelIDsAndChain() async throws {
        let database = try DatabaseService(path: ":memory:")
        let bot = try await storeBot(in: database)
        let maximumLength = String(repeating: "a", count: 256)
        #expect(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: [maximumLength, "0.a_b-c", "Z"]) != nil)

        let invalid = [
            "", "-arg", ".start", "_start", "a/b", "a b", "a\nb", "a\0b", "é", "aé", maximumLength + "a",
            "auto", "default", "latest", "latest-class", "class-latest",
        ]
        for model in invalid {
            #expect(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: [model]) == nil, "\(model.debugDescription)")
            #expect(NativeCodexBackupEdit(bot: bot, primaryModel: model, models: []) == nil, "\(model.debugDescription)")
        }
        for models in [["backup", "backup"], ["primary"], ["a", "b", "c", "d"]] {
            #expect(NativeCodexBackupEdit(bot: bot, primaryModel: "primary", models: models) == nil, "\(models)")
        }
    }

    private func storeBot(
        in database: DatabaseService,
        id: String = "bot",
        threadID: String = "thread",
        selection: String = #"{"instanceId":"codex","model":"primary"}"#
    ) async throws -> Bot {
        let raw = """
            {"id":"\(id)","threadId":"\(threadID)","name":"Original Name","title":"","description":"",
             "notifications":false,"color":"#000000","unread":false,"createdAt":1,
             "modelSelection":\(selection),"futureSetting":{"nested":"preserved"}}
            """
        try await database.upsertBot(.init(id: id, name: "Original Name", threadId: threadID, createdAt: 1, rawJSON: raw))
        try await database.upsertThread(.init(id: threadID, title: "Main", botId: id))
        return try JSONDecoder().decode(Bot.self, from: Data(raw.utf8))
    }

    private func expectRejected(
        in database: DatabaseService, id: String, patch: BotProfilePatch,
        edit: NativeCodexBackupEdit? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let before = try #require(try await database.loadBot(id: id))
        await #expect(throws: (any Error).self, sourceLocation: sourceLocation) {
            try await database.updateDesktopBotProfile(id: id, patch: patch, backupEdit: edit)
        }
        #expect(try await database.loadBot(id: id) == before, sourceLocation: sourceLocation)
    }
}
