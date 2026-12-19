#if os(macOS)
import Foundation
import Testing
@testable import CompanionCore

/// The inner stream deliberately has no cancellation callback. Only the
/// client that received the handle can stop the pending transport.
private final class PendingLineRequest: DirectLLMStreamTransportProtocol, DirectLLMStreamTaskHandle, @unchecked Sendable {
    enum Delivery { case immediate, delayed }
    enum Ending { case pending, complete, failed, done }
    enum FixtureError: Error { case lineReadFailed }

    static let request = DirectLLMStreamRequest(
        provider: .openAICompatible, model: "fixture",
        messages: [DirectLLMChatMessage(role: "user", content: "Stream")]
    )

    private let delivery: Delivery
    private let ending: Ending
    private let lock = NSLock()
    private var callback: (@Sendable (DirectLLMStreamTaskHandle) -> Void)?
    private var count = 0

    init(_ delivery: Delivery = .immediate, ending: Ending = .pending) {
        self.delivery = delivery
        self.ending = ending
    }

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
            if ending == .failed {
                stream.yield("data: malformed payload")
                stream.yield("")
            }
            let frame = ending == .done
                ? #"data: {"choices":[{"delta":{"content":"Final text"},"finish_reason":"length"}]}"#
                : #"data: {"choices":[{"delta":{"content":"Hello"}}]}"#
            stream.yield(frame)
            stream.yield("")
            switch ending {
            case .pending: break
            case .complete: stream.finish()
            case .failed: stream.finish(throwing: FixtureError.lineReadFailed)
            case .done:
                stream.yield("data: [DONE]")
                stream.yield("")
            }
        }
    }

    func makeClient() -> DirectLLMStreamingClient {
        let resolver = NativeInfisicalResolver(environmentValue: { _ in "fixture" })
        return DirectLLMStreamingClient(resolver: resolver, transport: self)
    }

    func consume(stopEarly: Bool = true) async throws -> DirectLLMStreamDelta? {
        var first: DirectLLMStreamDelta?
        for try await delta in makeClient().streamTurn(Self.request) {
            if first == nil { first = delta }
            if stopEarly { break }
        }
        return first
    }
}

private final class PendingSSEURLProtocol: URLProtocol, @unchecked Sendable {
    static func stoppedNotification(for host: String) -> Notification.Name {
        Notification.Name("PendingSSEURLProtocol.stopped.\(host)")
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".direct-stream-lifetime.invalid") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var frames = #"data: {"choices":[{"delta":{"content":"Hello"}}]}"# + "\n\n"
        if url.host?.hasPrefix("done-") == true {
            frames += "data: [DONE]\n\n"
        }
        client?.urlProtocol(self, didLoad: Data(frames.utf8))
        // Leave the response open so only cancellation stops loading.
    }

    override func stopLoading() {
        guard let host = request.url?.host else { return }
        NotificationCenter.default.post(name: Self.stoppedNotification(for: host), object: nil)
    }
}

@Suite("Direct model request lifetime", .timeLimit(.minutes(1)))
struct DirectRequestLifetimeTests {
    private enum URLSessionFixtureError: Error { case timedOutWaitingForResponseAndStop }

    @Test(arguments: [false, true])
    func earlyExitOrDoneStopsURLSessionLoading(providerFinishes: Bool) async throws {
        try await confirmation("URLSession stops the response once", expectedCount: 1) { stopLoading in
            let prefix = providerFinishes ? "done-" : "break-"
            let host = "\(prefix)\(UUID().uuidString.lowercased()).direct-stream-lifetime.invalid"
            let (stops, stopped) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let center = NotificationCenter.default
            let observer = center.addObserver(
                forName: PendingSSEURLProtocol.stoppedNotification(for: host), object: nil, queue: nil
            ) { _ in
                stopLoading()
                stopped.yield(())
            }
            defer { center.removeObserver(observer) }

            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [PendingSSEURLProtocol.self]
            configuration.timeoutIntervalForResource = 60
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            let client = DirectLLMStreamingClient(
                resolver: NativeInfisicalResolver(environmentValue: { _ in "fixture" }),
                transport: URLSessionDirectLLMStreamTransport(session: session), operatorAllowedHosts: [host]
            )
            let request = DirectLLMStreamRequest(
                provider: .openAICompatible, model: "fixture",
                messages: [DirectLLMChatMessage(role: "user", content: "Stream")], baseURL: "https://\(host)"
            )
            let deltas = try await withThrowingTaskGroup(of: [DirectLLMStreamDelta].self) { group in
                group.addTask {
                    var deltas: [DirectLLMStreamDelta] = []
                    for try await delta in client.streamTurn(request) {
                        deltas.append(delta)
                        if !providerFinishes { break }
                    }
                    var stopIterator = stops.makeAsyncIterator()
                    guard await stopIterator.next() != nil else { throw CancellationError() }
                    return deltas
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(5))
                    throw URLSessionFixtureError.timedOutWaitingForResponseAndStop
                }
                defer { group.cancelAll() }
                let result = try await group.next()
                return try #require(result)
            }
            let expected: [DirectLLMStreamDelta] = providerFinishes
                ? [.text("Hello"), .completed(finishReason: "stop")]
                : [.text("Hello")]
            #expect(deltas == expected)
        }
    }

    @Test func scopedExitStopsTheRequestEvenWhenTheStreamIsRetained() async throws {
        let transport = PendingLineRequest()
        let retained = try await transport.makeClient().withTurnStream(PendingLineRequest.request) { stream in
            var iterator = stream.makeAsyncIterator()
            let first = try await iterator.next()
            #expect(first == .text("Hello"))
            return stream
        }
        withExtendedLifetime(retained) {
            #expect(transport.cancellations == 1)
        }
    }

    @Test func breakingTheLoopStopsTheRequestEvenWhenTheStreamIsRetained() async throws {
        let transport = PendingLineRequest()
        let stream = transport.makeClient().streamTurn(PendingLineRequest.request)
        var first: DirectLLMStreamDelta?
        for try await delta in stream {
            first = delta
            break
        }
        #expect(first == .text("Hello"))
        withExtendedLifetime(stream) {
            #expect(transport.cancellations == 1)
        }
    }

    @Test(arguments: [false, true])
    func failedLineReadCancelsTheHandle(delayed: Bool) async throws {
        let transport = PendingLineRequest(delayed ? .delayed : .immediate, ending: .failed)
        try await transport.makeClient().withTurnStream(PendingLineRequest.request) { stream in
            var iterator = stream.makeAsyncIterator()
            let first = try await iterator.next()
            #expect(first == .text("Hello"))
            do {
                _ = try await iterator.next()
                Issue.record("Expected the transport's line-read error")
            } catch {
                #expect(error as? PendingLineRequest.FixtureError == .lineReadFailed)
            }
            if delayed {
                #expect(transport.cancellations == 0)
                try transport.deliverHandle()
            }
            #expect(transport.cancellations == 1)
        }
    }

    @Test func lateHandleIsCancelledOnDelivery() async throws {
        let request = PendingLineRequest(.delayed)
        let first = try await request.consume()
        #expect(first == .text("Hello"))
        #expect(request.cancellations == 0)
        try request.deliverHandle()
        #expect(request.cancellations == 1)
    }

    @Test(arguments: [false, true])
    func doneKeepsOneExplicitFinishReasonAndStopsTheRequest(delayed: Bool) async throws {
        let transport = PendingLineRequest(delayed ? .delayed : .immediate, ending: .done)
        var deltas: [DirectLLMStreamDelta] = []
        for try await delta in transport.makeClient().streamTurn(PendingLineRequest.request) {
            deltas.append(delta)
        }
        #expect(deltas == [.text("Final text"), .completed(finishReason: "length")])
        if delayed {
            #expect(transport.cancellations == 0)
            try transport.deliverHandle()
        }
        #expect(transport.cancellations == 1)
    }

    @Test func normalEndDoesNotCancelTheRequest() async throws {
        let request = PendingLineRequest(ending: .complete)
        let first = try await request.consume(stopEarly: false)
        #expect(first == .text("Hello"))
        #expect(request.cancellations == 0)
    }
}
#endif
