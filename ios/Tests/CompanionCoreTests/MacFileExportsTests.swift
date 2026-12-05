// The two files File saves for the computer, and the form that makes a room
// (BF-2729).
#if os(macOS)
import XCTest
@testable import CompanionCore

final class MacFileExportsTests: XCTestCase {
    // MARK: - The playbook's file name

    func testANameBecomesOneLowerCaseFileWord() {
        XCTAssertEqual(MacFileExports.fileWord("Release Team", fallback: "x"), "release-team")
        XCTAssertEqual(MacFileExports.fileWord("  Ops & Data  ", fallback: "x"), "ops-data")
        XCTAssertEqual(MacFileExports.fileWord("Team 24/7!", fallback: "x"), "team-24-7")
        XCTAssertEqual(MacFileExports.fileWord("CAFÉ", fallback: "x"), "caf")
    }

    func testANameWithNothingLeftTakesTheFallback() {
        XCTAssertEqual(MacFileExports.fileWord("", fallback: "botfleet-team"), "botfleet-team")
        XCTAssertEqual(MacFileExports.fileWord("---", fallback: "botfleet-team"), "botfleet-team")
    }

    func testThePlaybookIsNamedAfterTheTeam() throws {
        let playbook = try JSONDecoder().decode(
            MacFileExports.Playbook.self,
            from: Data(##"{"name":"Night Shift","members":3,"markdown":"# Night Shift"}"##.utf8)
        )
        XCTAssertEqual(playbook.members, 3)
        XCTAssertEqual(playbook.fileName, "night-shift.md")
    }

    // MARK: - The conversations file

    func testEveryLineAfterTheFirstIsIndentedAndStringsAreLeftAlone() throws {
        let answer = Data(
            #"{"exportedAt":"2026-11-29T10:00:00.000Z","conversationCount":2,"conversations":[{"threadId":"a","messages":[{"text":"a {\"b\": [1]}","n":1.50,"ok":true,"none":null}]},{"threadId":"b","messages":[]}]}"#.utf8
        )
        let saved = try MacFileExports.Conversations(answer: answer)
        let expected = """
        {
          "exportedAt": "2026-11-29T10:00:00.000Z",
          "conversationCount": 2,
          "conversations": [
            {
              "threadId": "a",
              "messages": [
                {
                  "text": "a {\\"b\\": [1]}",
                  "n": 1.50,
                  "ok": true,
                  "none": null
                }
              ]
            },
            {
              "threadId": "b",
              "messages": []
            }
          ]
        }
        """
        XCTAssertEqual(String(decoding: saved.file, as: UTF8.self), expected)
        XCTAssertEqual(saved.conversationCount, 2)
        XCTAssertEqual(saved.fileName, "botfleet-conversations-2026-11-29.json")
    }

    func testWhitespaceOutsideStringsIsReplacedRatherThanKept() {
        let saved = MacFileExports.indented(Data(#"{ "a" : 1 , "b": [ ] , "c":{} }"#.utf8))
        XCTAssertEqual(String(decoding: saved, as: UTF8.self), "{\n  \"a\": 1,\n  \"b\": [],\n  \"c\": {}\n}")
    }

    func testAnEscapeInsideAStringDoesNotEndTheString() {
        let saved = MacFileExports.indented(Data(#"{"a":"x\", y: {z}\n","b":2}"#.utf8))
        XCTAssertEqual(
            String(decoding: saved, as: UTF8.self),
            "{\n  \"a\": \"x\\\", y: {z}\\n\",\n  \"b\": 2\n}"
        )
    }

    func testAnAnswerAlreadyIndentedIsIndentedAnew() {
        let saved = MacFileExports.indented(Data("{\n    \"list\": [\n        1,\n        2\n    ],\n  \"flag\": true\n}".utf8))
        XCTAssertEqual(String(decoding: saved, as: UTF8.self), "{\n  \"list\": [\n    1,\n    2\n  ],\n  \"flag\": true\n}")
    }

    func testAnAnswerWithoutTheStampOrTheCountIsRefused() {
        XCTAssertThrowsError(try MacFileExports.Conversations(answer: Data(#"{"conversationCount":2}"#.utf8))) {
            XCTAssertEqual($0 as? MacFileExportError, .unreadableAnswer)
        }
        XCTAssertThrowsError(try MacFileExports.Conversations(answer: Data(#"{"exportedAt":"2026-11-29"}"#.utf8)))
        XCTAssertThrowsError(try MacFileExports.Conversations(answer: Data(#"{"exportedAt":"2026-11-29","conversationCount":"two"}"#.utf8)))
        XCTAssertThrowsError(try MacFileExports.Conversations(answer: Data("not json".utf8)))
    }

    func testTheSavePanelIsASheetOnlyWhileTheWindowIsOnScreen() {
        XCTAssertTrue(MacFileExports.presentsAsSheet(windowPresent: true, windowVisible: true, windowMiniaturized: false))
        XCTAssertFalse(MacFileExports.presentsAsSheet(windowPresent: false, windowVisible: false, windowMiniaturized: false))
        XCTAssertFalse(MacFileExports.presentsAsSheet(windowPresent: true, windowVisible: false, windowMiniaturized: false))
        XCTAssertFalse(MacFileExports.presentsAsSheet(windowPresent: true, windowVisible: true, windowMiniaturized: true))
    }

    func testTheNoticeCountsInWords() {
        XCTAssertEqual(MacFileExports.savedNotice(botCount: 1), "1 bot exported.")
        XCTAssertEqual(MacFileExports.savedNotice(botCount: 12), "12 bots exported.")
        XCTAssertEqual(MacFileExports.savedNotice(conversationCount: 1), "1 conversation exported.")
        XCTAssertEqual(MacFileExports.savedNotice(conversationCount: 0), "0 conversations exported.")
    }

    /// A bot left out of the file is named in the notice, so the loss is
    /// never quiet.
    func testTheNoticeNamesTheBotsLeftOut() {
        XCTAssertEqual(
            MacFileExports.savedNotice(botCount: 3, skippedBotNames: []),
            "3 bots exported."
        )
        XCTAssertEqual(
            MacFileExports.savedNotice(botCount: 3, skippedBotNames: ["Ada"]),
            "3 bots exported. Ada was left out because its record could not be read."
        )
        XCTAssertEqual(
            MacFileExports.savedNotice(botCount: 3, skippedBotNames: ["Ada", "Bo"]),
            "3 bots exported. Ada and Bo were left out because their records could not be read."
        )
        XCTAssertEqual(
            MacFileExports.savedNotice(botCount: 3, skippedBotNames: ["Ada", "Bo", "Cy"]),
            "3 bots exported. Ada, Bo and Cy were left out because their records could not be read."
        )
        XCTAssertEqual(
            MacFileExports.savedNotice(conversationCount: 2, skippedBotNames: ["Ada"]),
            "2 conversations exported. Ada was left out because its record could not be read."
        )
    }

    // MARK: - The room form

    private let roster = ["one", "two", "three"]

    func testMembersKeepTheRostersOrderHoweverTheyWereChosen() {
        let form = MacNewRoomForm.submission(
            name: "Desk", roster: roster, members: ["three", "one"], responderKind: "everyone",
            leadBotId: "", cwd: "/tmp", bulletin: ""
        )
        XCTAssertEqual(form.memberIds, ["one", "three"])
        XCTAssertEqual(form.name, "Desk")
        XCTAssertEqual(form.cwd, "/tmp")
        XCTAssertEqual(form.defaultResponder, GroupResponder(kind: "everyone"))
    }

    func testOnlyALeadBotCarriesABot() {
        func responder(_ kind: String, lead: String) -> GroupResponder? {
            MacNewRoomForm.submission(
                name: "", roster: roster, members: ["one"], responderKind: kind,
                leadBotId: lead, cwd: "", bulletin: ""
            ).defaultResponder
        }
        XCTAssertEqual(responder("member", lead: "one"), GroupResponder(kind: "member", botId: "one"))
        XCTAssertEqual(responder("mentions", lead: "one"), GroupResponder(kind: "mentions", botId: nil))
        XCTAssertEqual(responder("everyone", lead: "one"), GroupResponder(kind: "everyone"))
    }

    func testALeadBotIsAlwaysAMemberSoTheHarnessTakesTheMode() {
        // The harness refuses the lead-bot mode whose bot is not a member, so
        // a lead that was never picked, or that just left, becomes the first
        // member;  with no member the mode is dropped.
        func lead(members: Set<String>, picked: String) -> String? {
            MacNewRoomForm.submission(
                name: "", roster: roster, members: members, responderKind: "member",
                leadBotId: picked, cwd: "", bulletin: ""
            ).defaultResponder?.botId
        }
        XCTAssertEqual(lead(members: ["two", "three"], picked: ""), "two")
        XCTAssertEqual(lead(members: ["three", "two"], picked: "one"), "two")
        XCTAssertEqual(lead(members: ["two"], picked: "three"), "two")
        XCTAssertNil(lead(members: [], picked: "one"))
    }

    func testAJoiningBotBecomesTheLeadOnlyWhenThereWasNone() {
        XCTAssertEqual(
            MacNewRoomForm.leadBot(toggling: "two", members: ["one", "two"], leadBotId: "", roster: roster), "two"
        )
        XCTAssertEqual(
            MacNewRoomForm.leadBot(toggling: "two", members: ["one", "two"], leadBotId: "one", roster: roster), "one"
        )
    }

    func testALeavingLeadHandsTheLeadToTheFirstMemberLeft() {
        XCTAssertEqual(
            MacNewRoomForm.leadBot(toggling: "one", members: ["three", "two"], leadBotId: "one", roster: roster), "two"
        )
        XCTAssertEqual(
            MacNewRoomForm.leadBot(toggling: "two", members: ["one"], leadBotId: "one", roster: roster), "one"
        )
        XCTAssertEqual(
            MacNewRoomForm.leadBot(toggling: "one", members: [], leadBotId: "one", roster: roster), ""
        )
    }

    func testTheFormSendsWithAMemberAndOnlyOnceAtATime() {
        XCTAssertTrue(MacNewRoomForm.canSubmit(memberCount: 1, sending: false))
        XCTAssertFalse(MacNewRoomForm.canSubmit(memberCount: 0, sending: false))
        XCTAssertFalse(MacNewRoomForm.canSubmit(memberCount: 2, sending: true))
    }

    func testTheDisconnectedRefusalSaysHowToReconnect() {
        XCTAssertEqual(
            MacNewRoomForm.Error.disconnected.errorDescription,
            "Connect to This Mac or a BotFleet Server to create a room."
        )
    }
}
#endif
