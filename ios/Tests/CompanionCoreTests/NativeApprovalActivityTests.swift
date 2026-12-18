import Foundation
import Testing
@testable import CompanionCore

struct NativeApprovalActivityTests {
    private static let threadID = "fixture-main-thread"
    private static let deviceID = "3ddfd50d-b38e-4456-8bad-15439c209aa9"
    private static let requestID = "70812673-ea63-4a46-8664-29653676d63e"
    private static let now = Date(timeIntervalSince1970: 1_700_000_000.75)
    private static let openedAt = Date(timeIntervalSince1970: 1_699_999_985.25)

    @Test
    func neverOpensAnApprovalForATruncatedOperation() async throws {
        let broker = NativeInteractiveApprovalBroker(timeout: .milliseconds(50))
        let opened = await broker.openTurn(
            threadID: Self.threadID, botID: "fixture", generation: UUID(), authorization: nil, isWindow: true
        )
        let turn = try #require(opened)
        let operation = String(repeating: "💠", count: 1_024) + " extra"
        let reply = await turn.request(tool: "shell", description: operation)
        let after = await broker.pendingSnapshot()
        #expect(reply == nil)
        #expect(after.revision == 0)
        await broker.closeTurn(turn)
    }

    @Test
    func aPreviewThatChangesTheOperationRequiresReview() throws {
        let bot = try Self.bot()
        var card = Self.card()
        for operation in ["first\nsecond", "tool \"a  b\"", "", String(repeating: "💠", count: 97)] {
            card.card?.subtitle = operation
            let payload = try #require(Self.payload(bot: bot, message: card))
            let preview = try Self.decode(payload).contentState.line
            #expect(preview.hasSuffix("…"))
            #expect(preview.utf8.count <= 384)
        }
        let complete = String(repeating: "💠", count: 96)
        #expect(NativeApprovalActivity.permissionPreview(complete) == complete)
    }

    @Test
    func startDecodesTheWidgetContractWithTheExactRecipientAndMessage() throws {
        let bot = try Self.bot()
        let card = Self.card()
        let wire = try #require(Self.payload(bot: bot, message: card))
        let blob = try JSONSerialization.data(withJSONObject: wire)
        let aps = try JSONDecoder().decode(Envelope.self, from: blob).aps
        let parts = try #require(wire["aps"] as? [String: Any])
        #expect(Set(parts.keys) == ["timestamp", "event", "attributes-type", "attributes", "content-state", "alert"])
        #expect(aps.timestamp == 1_700_000_000)
        #expect(aps.event == "start")
        #expect(aps.attributesType == "BotActivityAttributes")
        #expect(aps.attributes.botId == bot.id)
        #expect(aps.attributes.threadId == Self.threadID)
        #expect(aps.attributes.approvalPairingId == Self.deviceID)
        #expect(aps.attributes.name == bot.name)
        #expect(aps.attributes.color == "blue")
        #expect(aps.contentState.face == "thinking")
        #expect(aps.contentState.kind == "needsYou")
        #expect(aps.contentState.since == Self.openedAt)
        #expect(aps.contentState.requestId == Self.requestID)
        #expect(aps.contentState.messageId == card.id)
        #expect(aps.contentState.options == ["Allow Once", "Deny"])
        #expect(aps.contentState.isPermission)
        #expect(aps.alert.title == aps.contentState.headline)
        #expect(aps.alert.body == aps.contentState.line)
    }

    @Test
    func preservesExactUTF8ChoicesInAnOwnedSecondaryConversation() throws {
        var bot = try Self.bot()
        bot.tasks = [BotTask(threadId: "fixture-task", title: "Other", createdAt: 1)]
        bot.color = "#377FE6"
        let choices = ["Cafe\u{301}", #"Keep /draft or "retry""#]
        let payload = try #require(Self.payload(
            bot: bot, message: Self.card(options: choices, permission: false), threadID: "fixture-task"
        ))
        let aps = try Self.decode(payload)
        #expect(aps.attributes.threadId == "fixture-task")
        #expect(aps.attributes.color == "#377FE6")
        #expect(!aps.contentState.isPermission)
        #expect(aps.contentState.options.map { Data($0.utf8) } == choices.map { Data($0.utf8) })
    }

    @Test
    func redactsRecognizedCredentialsBeforeTruncatingDisplayCopy() throws {
        let providerFixture = "sk" + "_live_" + String(repeating: "0", count: 18)
        let companionFixture = "bf" + "_tok_" + String(repeating: "a", count: 43)
        let inviteFixture = "omb" + "_pair_" + String(repeating: "b", count: 43)
        let bridgeFixture = "bf" + "_brd_" + String(repeating: "c", count: 32)
        let gateFixture = "BF" + "_GATE_" + String(repeating: "d", count: 32)
        var bot = try Self.bot()
        bot.name = "Fixture \(providerFixture)"
        bot.color = companionFixture
        var row = Self.card()
        row.card?.subtitle = "Review \(bridgeFixture) \(gateFixture) \(companionFixture) and \(inviteFixture). "
            + String(repeating: "x", count: 338) + " \(providerFixture). " + String(repeating: "💠", count: 20)
        let payload = try #require(Self.payload(bot: bot, message: row))
        let aps = try Self.decode(payload)
        let serialized = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        #expect(aps.attributes.color == "gray")
        #expect(aps.attributes.name.contains("redacted"))
        #expect(aps.contentState.line.contains("redacted"))
        #expect(aps.contentState.line.hasSuffix("…"))
        #expect(aps.contentState.line.utf8.count <= 384)
        #expect(!serialized.contains(providerFixture))
        #expect(!serialized.contains(companionFixture))
        #expect(!serialized.contains(inviteFixture))
        #expect(!serialized.contains(bridgeFixture))
        #expect(!serialized.contains(gateFixture))
        #expect(!aps.contentState.line.contains("sk" + "_live_"))
    }

    @Test
    func refusesUnrelatedCardsAndClosedOrArchivedRequests() throws {
        var bot = try Self.bot()
        let pending = Self.card()
        #expect(Self.payload(bot: bot, message: pending, threadID: "another-thread") == nil)
        #expect(Self.payload(bot: bot, message: pending, deviceID: "another/device") == nil)
        #expect(Self.payload(bot: bot, message: pending, deviceID: "") == nil)
        bot.id = "invalid/bot"
        #expect(Self.payload(bot: bot, message: pending) == nil)

        bot = try Self.bot()
        var archived = BotTask(threadId: "archived-thread", title: "Archived", createdAt: 1)
        archived.archivedAt = 2
        bot.tasks = [archived]
        #expect(Self.payload(bot: bot, message: pending, threadID: archived.threadId) == nil)

        var invalid = pending
        invalid.role = .user
        #expect(Self.payload(bot: bot, message: invalid) == nil)
        invalid = pending
        invalid.from = Sender(botId: "unrelated-bot", name: "Other", color: "gray")
        #expect(Self.payload(bot: bot, message: invalid) == nil)
        invalid = pending
        invalid.kind = .text
        #expect(Self.payload(bot: bot, message: invalid) == nil)
        invalid = pending
        invalid.id = "stored-message"
        #expect(Self.payload(bot: bot, message: invalid) == nil)
        invalid = pending
        invalid.card?.requestId = "not-a-native-request"
        invalid.id = "native-approval-not-a-native-request"
        #expect(Self.payload(bot: bot, message: invalid) == nil)
        invalid = pending
        invalid.card?.answered = "Allow Once"
        #expect(Self.payload(bot: bot, message: invalid) == nil)
        invalid = pending
        invalid.card?.dismissed = true
        #expect(Self.payload(bot: bot, message: invalid) == nil)
        invalid = pending
        invalid.at = .infinity
        #expect(Self.payload(bot: bot, message: invalid) == nil)
    }

    @Test
    func refusesUnsafeChoicesWithoutRewritingActions() throws {
        let bot = try Self.bot()
        let tokenFixture = "bf" + "_tok_" + String(repeating: "z", count: 43)
        let cases = [
            [], [""], ["  "], ["Start\nNow"], ["Keep", "Keep"],
            ["Café", "Cafe\u{301}"], [tokenFixture], ["Use key \(tokenFixture)"],
            [String(repeating: "💠", count: 129)], (1...9).map { "Choice \($0)" }
        ]
        for options in cases {
            #expect(Self.payload(bot: bot, message: Self.card(options: options, permission: false)) == nil)
        }
        let incorrectPermit = Self.card(options: ["Always Allow", "Deny"])
        #expect(Self.payload(bot: bot, message: incorrectPermit) == nil)
        var standing = Self.card()
        standing.card?.allowKey = "fixture-grant"
        #expect(Self.payload(bot: bot, message: standing) == nil)
    }

    @Test
    func enforcesFourKiBAfterEscapingAndNeverCutsAnOption() throws {
        let bot = try Self.bot()
        let options = (1...8).map { "\($0)" + String(repeating: "\\", count: 495) }
        #expect(Self.payload(bot: bot, message: Self.card(options: options, permission: false)) == nil)

        let fitting = Array(options.prefix(3))
        let payload = try #require(Self.payload(bot: bot, message: Self.card(options: fitting, permission: false)))
        let data = try JSONSerialization.data(withJSONObject: payload)
        #expect(data.count <= 4_096)
        #expect(try Self.decode(payload).contentState.options == fitting)
    }

    private static func payload(
        bot: Bot, message: Message, threadID: String = NativeApprovalActivityTests.threadID,
        deviceID: String = NativeApprovalActivityTests.deviceID
    ) -> [String: Any]? {
        NativeApprovalActivity.payload(bot: bot, threadID: threadID, message: message, deviceID: deviceID, now: now)
    }

    private static func bot() throws -> Bot {
        try JSONDecoder().decode(Bot.self, from: Data(#"""
        {"id":"fixture-bot","threadId":"fixture-main-thread","name":"Fixture Bot","title":"Assistant",
        "description":"","notifications":false,"color":"blue","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
        """#.utf8))
    }

    private static func card(options: [String] = ["Allow Once", "Deny"], permission: Bool = true) -> Message {
        Message(
            id: "native-approval-\(requestID)", role: .bot, kind: .options, at: openedAt.timeIntervalSince1970 * 1_000,
            card: OptionCard(title: "Review Request", subtitle: "Check the proposed change.", options: options,
                             requestId: requestID, tool: permission ? "Fixture Tool" : nil)
        )
    }

    private static func decode(_ payload: [String: Any]) throws -> APS {
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(Envelope.self, from: data).aps
    }

    /// The relevant fields from BotActivityAttributes and ContentState, using
    /// Foundation's default Date decoder just as ActivityKit does.
    private struct Envelope: Decodable { let aps: APS }

    private struct APS: Decodable {
        let timestamp: Int
        let event: String
        let attributesType: String
        let attributes: Attributes
        let contentState: State
        let alert: Alert

        enum CodingKeys: String, CodingKey {
            case timestamp, event, attributes, alert
            case attributesType = "attributes-type"
            case contentState = "content-state"
        }
    }

    private struct Attributes: Decodable {
        let botId: String
        let threadId: String
        let approvalPairingId: String
        let name: String
        let color: String
    }

    private struct State: Decodable {
        let face: String
        let kind: String
        let headline: String
        let line: String
        let requestId: String
        let options: [String]
        let isPermission: Bool
        let since: Date
        let messageId: String
    }

    private struct Alert: Decodable {
        let title: String
        let body: String
    }
}
