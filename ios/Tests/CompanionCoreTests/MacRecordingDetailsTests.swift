import Foundation
import Testing
@testable import CompanionCore

struct MacRecordingDetailsTests {
    private func savedMessage() throws -> Message {
        try JSONDecoder().decode(Message.self, from: Data(#"""
        {
          "id": "saved",
          "role": "user",
          "kind": "text",
          "at": 1700000000000,
          "text": "Book the room for Thursday.",
          "queued": false,
          "queueId": "earlier-queue-id",
          "recording": {
            "path": "/api/attachments/7e62ef5f-3b5f-4dcf-9cad-e870b6c6d633.wav",
            "mime": "audio/wav",
            "transcript": "  Book the room\nfor Tuesday. ",
            "engine": "apple-on-device"
          },
          "recordingReview": {
            "correction": "I said Thursday.",
            "comment": "The date is easy to mishear.",
            "updatedAt": 1700000060000
          },
          "translation": {
            "language": "Spanish",
            "text": "Reserva la sala para el jueves.",
            "provider": "fixture"
          }
        }
        """#.utf8))
    }

    @Test func decodedDetailsKeepOriginalWordsSeparateFromSentText() throws {
        let message = try savedMessage()
        let details = try #require(MacRecordingDetails(message: message))

        #expect(details.transcript == "  Book the room\nfor Tuesday. ")
        #expect(details.transcript != message.text)
        #expect(details.correction == "I said Thursday.")
        #expect(details.note == "The date is easy to mishear.")
        #expect(details.translation == "Reserva la sala para el jueves.")
        #expect(details.language == "Spanish")
    }

    @Test func blankDetailsAndMissingAnnotationsAreAbsent() throws {
        var message = try savedMessage()
        message.recording?.transcript = "\n\t "
        message.recordingReview?.correction = ""
        message.recordingReview?.comment = " \n"
        message.translation?.text = " \t"
        let blank = try #require(MacRecordingDetails(message: message))

        #expect(blank.transcript == nil)
        #expect(blank.correction == nil)
        #expect(blank.note == nil)
        #expect(blank.translation == nil)
        #expect(blank.language == nil)

        message.recordingReview = nil
        message.translation = nil
        #expect(MacRecordingDetails(message: message) == blank)
    }

    @Test func detailsSurviveAnUnplayableRecordingReference() throws {
        var message = try savedMessage()
        let details = try #require(MacRecordingDetails(message: message))
        message.recording?.path = "/api/attachments/invalid-local-name.wav"
        let target = MacComposerTarget(
            generation: UUID(),
            address: .init(host: .nativeThisMac, destination: .bot("bot"), threadId: "conversation")
        )

        #expect(MacSavedRecording(message: message, target: target) == nil)
        #expect(MacRecordingDetails(message: message) == details)
    }

    @Test func onlySettledUserTextRowsWithARecordingQualify() throws {
        let saved = try savedMessage()
        var pending = saved
        pending.queued = true
        var placeholder = saved
        placeholder.queueId = saved.id
        var unidentified = saved
        unidentified.id = ""
        var bot = saved
        bot.role = .bot
        var system = saved
        system.role = .system
        var activity = saved
        activity.kind = .activity
        var unsaved = saved
        unsaved.recording = nil
        var command = saved
        command.command = MessageCommand(id: "command", name: "compact", source: "composer", role: "user")
        var card = saved
        card.card = OptionCard(title: "Choice", subtitle: "", options: [])
        var tool = saved
        tool.tool = ToolActivity(name: "Read")

        for message in [pending, placeholder, unidentified, bot, system, activity, unsaved, command, card, tool] {
            #expect(MacRecordingDetails(message: message) == nil)
        }
    }
}
