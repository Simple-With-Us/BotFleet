#if os(macOS)
import Foundation
import Testing
@testable import CompanionCore

/// The inner stream deliberately has no cancellation callback. Only the
/// client that received the handle can stop the pending transport.
private final class PendingLineRequest: DirectLLMStreamTransportProtocol, DirectLLMStreamTaskHandle, @unchecked Sendable {
    enum Delivery { case immediate, delayed, complete }
    private let delivery: Delivery
    private let lock = NSLock()
    private var callback: (@Sendable (DirectLLMStreamTaskHandle) -> Void)?
    private var count = 0

    init(_ delivery: Delivery) { self.delivery = delivery }
    var cancellations: Int { lock.withLock { count } }
    func cancel() { lock.withLock { count += 1 } }

    func deliverHandle() throws {
        let deliver = lock.withLock {
            let value = callback
            callback = nil
            return value
        }
        let action = try #require(deliver)
        action(self)
    }

    func openLineStream(
        for request: URLRequest,
        onTaskCreated: @Sendable @escaping (DirectLLMStreamTaskHandle) -> Void
    ) -> AsyncThrowingStream<String, Error> {
        if delivery == .delayed {
            lock.withLock { callback = onTaskCreated }
        } else {
            onTaskCreated(self)
        }
        return AsyncThrowingStream { stream in
            stream.yield(#"data: {"choices":[{"delta":{"content":"Hello"}}]}"#)
            stream.yield("")
            if delivery == .complete { stream.finish() }
        }
    }

    func consume(stopEarly: Bool = true) async throws -> DirectLLMStreamDelta? {
        let resolver = NativeInfisicalResolver(environmentValue: { _ in "fixture" })
        let client = DirectLLMStreamingClient(resolver: resolver, transport: self)
        let request = DirectLLMStreamRequest(
            provider: .openAICompatible, model: "fixture",
            messages: [DirectLLMChatMessage(role: "user", content: "Stream")]
        )
        var first: DirectLLMStreamDelta?
        for try await delta in client.streamTurn(request) {
            if first == nil { first = delta }
            if stopEarly { break }
        }
        return first
    }
}

@Suite("Direct model request lifetime", .timeLimit(.minutes(1)))
struct DirectRequestLifetimeTests {
    @Test func exitingAfterFirstDeltaStopsTheRequest() async throws {
        let request = PendingLineRequest(.immediate)
        let first = try await request.consume()
        #expect(first == .text("Hello"))
        #expect(request.cancellations == 1)
    }

    @Test func lateHandleIsCancelledOnDelivery() async throws {
        let request = PendingLineRequest(.delayed)
        let first = try await request.consume()
        #expect(first == .text("Hello"))
        #expect(request.cancellations == 0)
        try request.deliverHandle()
        #expect(request.cancellations == 1)
    }

    @Test func normalEndDoesNotCancelTheRequest() async throws {
        let request = PendingLineRequest(.complete)
        let first = try await request.consume(stopEarly: false)
        #expect(first == .text("Hello"))
        #expect(request.cancellations == 0)
    }
}
#endif
