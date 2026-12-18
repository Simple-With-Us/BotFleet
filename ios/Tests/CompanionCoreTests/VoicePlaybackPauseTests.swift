import XCTest
@testable import CompanionCore

@MainActor
final class VoicePlaybackPauseTests: XCTestCase {
    func testEndingInterruptionKeepsTheListenersPauseAcrossAnAudioBoundary() async throws {
        let pause = VoicePlaybackPause()
        pause.hold(.listener)
        pause.hold(.interruption)
        let (started, notification) = AsyncStream<Void>.makeStream()
        var completed = false
        let nextClip = Task {
            notification.yield(())
            try await pause.waitUntilPlaying()
            completed = true
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()

        pause.release(.interruption)
        XCTAssertTrue(pause.isPausedByListener)
        XCTAssertTrue(pause.isHeld)
        await Task.yield()
        XCTAssertFalse(completed)
        pause.release(.listener)
        try await nextClip.value
        XCTAssertTrue(completed)
    }

    func testListenerResumeCannotStartAudioDuringAnInterruption() {
        let pause = VoicePlaybackPause()
        pause.hold(.listener)
        pause.hold(.interruption)
        pause.release(.listener)
        XCTAssertFalse(pause.isPausedByListener)
        XCTAssertTrue(pause.isHeld)
        pause.release(.interruption)
        XCTAssertFalse(pause.isHeld)
    }

    func testStopUnblocksTheOldReadWithoutStartingAudio() async throws {
        let pause = VoicePlaybackPause()
        pause.hold(.listener)
        let (started, notification) = AsyncStream<Void>.makeStream()
        let nextUtterance = Task {
            notification.yield(())
            try await pause.waitUntilPlaying()
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        pause.stop()
        pause.release(.listener)
        do {
            try await nextUtterance.value
            XCTFail("Stopping an old read must not release its next utterance.")
        } catch is CancellationError {}
        try await VoicePlaybackPause().waitUntilPlaying()
    }

    func testTaskCancellationWakesAPausedRead() async throws {
        let pause = VoicePlaybackPause()
        pause.hold(.listener)
        let (started, notification) = AsyncStream<Void>.makeStream()
        let nextUtterance = Task {
            notification.yield(())
            try await pause.waitUntilPlaying()
        }
        var iterator = started.makeAsyncIterator()
        _ = await iterator.next()
        nextUtterance.cancel()
        do {
            try await nextUtterance.value
            XCTFail("Cancellation must not wait for the user to resume.")
        } catch is CancellationError {}
    }

    func testDraftProjectionUsesLiteralTextAndKeepsLongDrafts() {
        let text = "[voice_summary] These are my words. [/voice_summary]"
        XCTAssertEqual(SpeechProjection.segments(fromDraft: text).map(\.text), [text])
        XCTAssertTrue(SpeechProjection.segments(fromDraft: " \r\n\t").isEmpty)

        let long = String(repeating: "Read this note. ", count: 1_000)
        let segments = SpeechProjection.segments(fromDraft: long)
        XCTAssertGreaterThan(long.utf16.count, 12_000)
        XCTAssertTrue(segments.allSatisfy { $0.text.count <= SpeechProjection.maxSegmentCharacters })
        XCTAssertEqual(segments.map(\.text).joined(separator: " ").split(whereSeparator: \.isWhitespace).count, 3_000)
    }
}
