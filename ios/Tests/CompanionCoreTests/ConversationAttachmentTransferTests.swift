import Foundation
import XCTest
@testable import CompanionCore

final class ConversationAttachmentTransferTests: XCTestCase {
    @MainActor
    func testCancellationAllowsImmediateRetryAndIgnoresTheOldLoader() async throws {
        let transfer = ConversationAttachmentTransfer()
        let oldLoad = SuspendedAttachmentLoad()
        let newLoad = SuspendedAttachmentLoad()
        defer {
            oldLoad.finish(.success(Data()))
            newLoad.finish(.success(Data()))
        }
        let oldTask = try XCTUnwrap(transfer.start(isCurrent: { true }, load: oldLoad.load) { _ in
            XCTFail("Cancelled load delivered a result")
        })
        XCTAssertEqual(transfer.phase, .preparing)
        let oldStarted = await oldLoad.waitForStart(of: oldTask)
        XCTAssertTrue(oldStarted)
        let oldProgress = try XCTUnwrap(oldLoad.progress)
        oldProgress(60, 100)
        XCTAssertEqual(transfer.phase, .receiving(60, 100))

        transfer.cancel()
        XCTAssertTrue(oldTask.isCancelled)
        XCTAssertEqual(transfer.phase, .idle)

        var downloaded: Data?
        let newTask = try XCTUnwrap(transfer.start(isCurrent: { true }, load: newLoad.load) { result in
            downloaded = try? result.get()
        })
        XCTAssertEqual(transfer.phase, .preparing)
        oldProgress(70, 100)
        XCTAssertEqual(transfer.phase, .preparing)

        let newStarted = await newLoad.waitForStart(of: newTask)
        XCTAssertTrue(newStarted)
        let newProgress = try XCTUnwrap(newLoad.progress)
        newProgress(5, 20)
        XCTAssertEqual(transfer.phase, .receiving(5, 20))

        oldLoad.finish(.success(Data([1])))
        await oldTask.value
        oldProgress(6, 20)
        XCTAssertEqual(transfer.phase, .receiving(5, 20))
        XCTAssertNil(downloaded)

        let expected = Data([2])
        newProgress(20, 20)
        XCTAssertEqual(transfer.phase, .receiving(20, 20))
        newLoad.finish(.success(expected))
        await newTask.value
        XCTAssertEqual(downloaded, expected)
        XCTAssertEqual(transfer.phase, .idle)
    }

    @MainActor
    func testReleasingTransferCancelsSuspendedRequestBeforeLoaderReturns() async throws {
        var transfer: ConversationAttachmentTransfer? = ConversationAttachmentTransfer()
        weak var released = transfer
        let load = SuspendedAttachmentLoad()
        defer { load.finish(.success(Data())) }
        let task = try XCTUnwrap(transfer?.start(isCurrent: { true }, load: load.load) { _ in
            XCTFail("A dismissed transfer must never deliver its result")
        })
        let started = await load.waitForStart(of: task)
        XCTAssertTrue(started)
        transfer = nil
        XCTAssertNil(released)
        XCTAssertTrue(task.isCancelled)
        load.progress?(1, 2)
        load.finish(.success(Data([1, 2])))
        await task.value
    }

    @MainActor
    func testTargetLostDuringLoadSuppressesBothSuccessAndFailure() async throws {
        let outcomes: [Result<Data, AttachmentLoadFailure>] = [.success(Data([1])), .failure(.expected)]
        for outcome in outcomes {
            let transfer = ConversationAttachmentTransfer()
            let load = SuspendedAttachmentLoad()
            defer { load.finish(outcome) }
            var isCurrent = true
            let task = try XCTUnwrap(transfer.start(isCurrent: { isCurrent }, load: load.load) { _ in
                XCTFail("A load delivered a result after its attachment became stale")
            })
            let started = await load.waitForStart(of: task)
            XCTAssertTrue(started)
            isCurrent = false
            load.finish(outcome)
            await task.value
            XCTAssertEqual(transfer.phase, .idle)
        }
    }

    @MainActor
    func testCurrentFailureIsDelivered() async throws {
        let transfer = ConversationAttachmentTransfer()
        var receivedError: AttachmentLoadFailure?
        let task = try XCTUnwrap(transfer.start(isCurrent: { true }, load: { _ in
            throw AttachmentLoadFailure.expected
        }) { result in
            switch result {
            case .success:
                XCTFail("A failing load delivered data")
            case let .failure(error):
                receivedError = error as? AttachmentLoadFailure
            }
        })
        await task.value
        XCTAssertEqual(receivedError, .expected)
        XCTAssertEqual(transfer.phase, .idle)
    }

    @MainActor
    func testProgressIgnoresInvalidRegressingAndTotalChangingSamples() async throws {
        let transfer = ConversationAttachmentTransfer()
        let load = SuspendedAttachmentLoad()
        defer { load.finish(.success(Data())) }
        let task = try XCTUnwrap(transfer.start(isCurrent: { true }, load: load.load) { _ in })
        let started = await load.waitForStart(of: task)
        XCTAssertTrue(started)
        let progress = try XCTUnwrap(load.progress)

        for (received, total) in [(-1, 100), (1, 0), (101, 100), (1, ChatAttachments.fileMaxBytes + 1)] {
            progress(received, total)
            XCTAssertEqual(transfer.phase, .preparing)
        }
        progress(10, 100)
        XCTAssertEqual(transfer.phase, .receiving(10, 100))

        for (received, total) in [(9, 100), (11, 120), (101, 100)] {
            progress(received, total)
            XCTAssertEqual(transfer.phase, .receiving(10, 100))
        }
        progress(100, 100)
        XCTAssertEqual(transfer.phase, .receiving(100, 100))

        load.finish(.success(Data()))
        await task.value
        XCTAssertEqual(transfer.phase, .idle)
    }

    @MainActor
    func testStartRejectsAnUnauthorizedOrOverlappingLoad() async throws {
        let transfer = ConversationAttachmentTransfer()
        XCTAssertNil(transfer.start(isCurrent: { false }, load: { _ in
            XCTFail("An unauthorized load started")
            return Data()
        }) { _ in
            XCTFail("An unauthorized load delivered a result")
        })
        XCTAssertEqual(transfer.phase, .idle)

        let load = SuspendedAttachmentLoad()
        defer { load.finish(.success(Data())) }
        let task = try XCTUnwrap(transfer.start(isCurrent: { true }, load: load.load) { _ in })
        XCTAssertNil(transfer.start(isCurrent: { true }, load: { _ in
            XCTFail("An overlapping load started")
            return Data()
        }) { _ in
            XCTFail("An overlapping load delivered a result")
        })
        XCTAssertEqual(transfer.phase, .preparing)

        let started = await load.waitForStart(of: task)
        XCTAssertTrue(started)
        load.finish(.success(Data()))
        await task.value
        XCTAssertEqual(transfer.phase, .idle)
    }
}

private enum AttachmentLoadFailure: Error, Equatable {
    case expected
}

@MainActor
private final class SuspendedAttachmentLoad {
    private let started = AsyncStream<Void>.makeStream()
    private var completion: CheckedContinuation<Result<Data, AttachmentLoadFailure>, Never>?
    private(set) var progress: ConversationAttachmentProgressHandler?

    func load(_ progress: ConversationAttachmentProgressHandler?) async throws -> Data {
        self.progress = progress
        let result: Result<Data, AttachmentLoadFailure> = await withCheckedContinuation { continuation in
            completion = continuation
            started.continuation.yield(())
            started.continuation.finish()
        }
        return try result.get()
    }

    func waitForStart(of task: Task<Void, Never>) async -> Bool {
        // Unblock the test if the transfer returns before invoking the loader.
        Task {
            await task.value
            started.continuation.finish()
        }
        var events = started.stream.makeAsyncIterator()
        return await events.next() != nil
    }

    func finish(_ result: Result<Data, AttachmentLoadFailure>) {
        completion?.resume(returning: result)
        completion = nil
    }
}
