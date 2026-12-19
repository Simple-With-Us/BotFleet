import CoreFoundation
import Foundation

/// A driver stream can drop its presentation event during watchdog teardown.
/// Registering a broker card marks the provider attempt before observers see it.
final class NativeWindowApprovalAttempt: @unchecked Sendable {
    @TaskLocal static var current: NativeWindowApprovalAttempt?

    private let lock = NSLock()
    private var open = true
    private var presented = false

    func present() -> Bool {
        lock.withLock {
            guard open else { return false }
            presented = true
            return true
        }
    }

    func finish() -> Bool {
        lock.withLock {
            open = false
            return presented
        }
    }
}

/// Holds one-shot decisions for interactive native turns.
/// A request is never restored from disk, and a provider identifier never leaves its runner.
public actor NativeInteractiveApprovalBroker {
    public enum Decision: Equatable, Sendable {
        case allowOnce
        case deny
    }

    public struct Question: Equatable, Sendable {
        public struct Choice: Equatable, Sendable {
            public let label: String
            public let detail: String

            public init(label: String, detail: String) {
                self.label = label
                self.detail = detail
            }
        }

        static let maximumChoiceBytes = 512
        public let title: String
        public let prompt: String
        public let choices: [Choice]

        public init?(title: String, prompt: String, choices: [Choice]) {
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  (1...8).contains(choices.count),
                  Set(choices.map(\.label)).count == choices.count,
                  choices.allSatisfy({ Self.isValidLabel($0.label) }) else { return nil }
            self.title = NativeInteractiveApprovalBroker.displayText(title, maximumBytes: 512)
            self.prompt = NativeInteractiveApprovalBroker.displayText(prompt, maximumBytes: 4_096)
            self.choices = choices.map {
                Choice(label: $0.label, detail: NativeInteractiveApprovalBroker.displayText($0.detail, maximumBytes: 1_024))
            }
        }

        private static func isValidLabel(_ label: String) -> Bool {
            !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && label.utf8.count <= maximumChoiceBytes
                && !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
                && label.utf8.elementsEqual(Redact.redactSecretsInText(label).utf8)
        }
    }

    public struct Request: Equatable, Identifiable, Sendable {
        public enum Kind: Equatable, Sendable {
            case approval(tool: String, description: String)
            case question(Question)
        }

        public let id: String
        public let threadID: String
        public let botID: String
        public let generation: UUID
        public let kind: Kind
        let openedAt: Double

        public var tool: String {
            guard case .approval(let tool, _) = kind else { return "" }
            return tool
        }

        public var description: String {
            switch kind {
            case .approval(_, let description): description
            case .question(let question): question.prompt
            }
        }
    }

    public enum Event: Equatable, Sendable {
        case opened(Request)
        case settled(Request, Decision?)
        case questionSettled(Request, String?)
    }

    public struct Turn: Sendable {
        fileprivate let broker: NativeInteractiveApprovalBroker
        fileprivate let identity: UUID
        fileprivate let lifetime: NativeApprovalAuthorization
        fileprivate let gates: [NativeApprovalAuthorization]
        public let threadID: String
        public let botID: String
        public let generation: UUID
        let isWindow: Bool

        /// The caller owns the turn until it closes this handle.
        /// The scoped operation can return a stream before the engine turn finishes.
        public func withProviderContext<T: Sendable>(
            _ operation: @Sendable () async throws -> T
        ) async rethrows -> T {
            try await NativeInteractiveApprovalBroker.$providerTurn.withValue(self, operation: operation)
        }

        func request(tool: String, description: String, providerGate: NativeApprovalAuthorization? = nil) async -> Decision? {
            await requestForDelivery(tool: tool, description: description, providerGate: providerGate)?.value
        }

        func requestForDelivery(
            tool: String, description: String, providerGate: NativeApprovalAuthorization? = nil
        ) async -> ProviderResponse<Decision>? {
            // A permission is a decision about the whole operation. Never ask
            // for consent using only a prefix, even on the full Mac card.
            let safeTool = Redact.redactSecretsInText(tool)
            let safeDescription = Redact.redactSecretsInText(description)
            guard safeTool.utf8.count <= 512, safeDescription.utf8.count <= 4_096 else { return nil }
            let kind = Request.Kind.approval(tool: safeTool, description: safeDescription)
            guard let claim = await broker.request(in: self, kind: kind, providerGate: providerGate),
                  case .permission(let decision) = claim.reply else { return nil }
            return ProviderResponse(value: decision, delivery: claim.delivery)
        }

        func ask(
            _ question: Question, providerGate: NativeApprovalAuthorization? = nil,
            onOpened: (@Sendable () -> Void)? = nil
        ) async -> String? {
            await askForDelivery(question, providerGate: providerGate, onOpened: onOpened)?.value
        }

        func askForDelivery(
            _ question: Question, providerGate: NativeApprovalAuthorization? = nil,
            onOpened: (@Sendable () -> Void)? = nil
        ) async -> ProviderResponse<String>? {
            guard let claim = await broker.request(
                in: self, kind: .question(question), providerGate: providerGate, onOpened: onOpened
            ), case .answer(let answer) = claim.reply else { return nil }
            return ProviderResponse(value: answer, delivery: claim.delivery)
        }

        func matches(_ input: TurnInput) -> Bool {
            threadID.utf8.elementsEqual(input.threadId.utf8) && botID.utf8.elementsEqual(input.botId.utf8)
        }

        func answerFromWindow(_ request: Request, choice: String) async -> Bool {
            guard isWindow, request.generation == generation,
                  request.threadID.utf8.elementsEqual(threadID.utf8), request.botID.utf8.elementsEqual(botID.utf8) else { return false }
            switch request.kind {
            case .approval:
                let decision: Decision
                if choice.utf8.elementsEqual("Allow Once".utf8) { decision = .allowOnce }
                else if choice.utf8.elementsEqual("Deny".utf8) { decision = .deny }
                else { return false }
                return await broker.respondAndWaitForDelivery(
                    threadID: threadID, requestID: request.id, generation: generation, decision: decision, authorization: nil
                )
            case .question:
                return await broker.answerAndWaitForDelivery(
                    threadID: threadID, requestID: request.id, generation: generation, choice: choice, authorization: nil
                )
            }
        }
    }

    @TaskLocal static var providerTurn: Turn?

    static func displayText(_ text: String, maximumBytes: Int) -> String {
        let redacted = Redact.redactSecretsInText(text)
        if redacted.utf8.count <= maximumBytes { return redacted }
        return String(decoding: redacted.utf8.prefix(maximumBytes - 2), as: UTF8.self)
    }

    struct ProviderResponse<Value: Sendable>: Sendable {
        let value: Value
        fileprivate let delivery: NativeApprovalDelivery?

        var canDeliver: Bool { delivery?.validity.ifActive({ true }) ?? true }

        func recordDelivery(_ delivered: Bool) { delivery?.finish(delivered) }

        func write(_ send: () async -> Bool) async -> Bool {
            guard canDeliver, !Task.isCancelled else { return false }
            return await NativeCodexQuestionWrite.$validity.withValue(delivery?.validity, operation: send)
        }
    }

    private enum Reply: Sendable {
        case permission(Decision)
        case answer(String)
    }

    private struct Claim: Sendable {
        let reply: Reply
        let delivery: NativeApprovalDelivery?
    }

    private struct Pending {
        let request: Request
        let continuation: CheckedContinuation<Claim?, Never>
        let gates: [NativeApprovalAuthorization]
        let deadline: ContinuousClock.Instant
        let timeout: Task<Void, Never>
    }

    private let timeout: Duration
    private var turns: [Data: UUID] = [:]
    private var waiting: [String: Pending] = [:]
    private var observers: [UUID: AsyncStream<Event>.Continuation] = [:]
    private var revision: UInt64 = 0
    private var delivering = 0

    public init(timeout: Duration = .seconds(120)) {
        self.timeout = max(.zero, min(timeout, .seconds(300)))
    }

    public func openTurn(threadID: String, botID: String, generation: UUID) -> Turn? {
        openTurn(threadID: threadID, botID: botID, generation: generation, authorization: nil)
    }

    func openTurn(
        threadID: String, botID: String, generation: UUID,
        authorization: NativeApprovalAuthorization?,
        deviceAuthorization: NativeApprovalAuthorization? = nil,
        isWindow: Bool = false
    ) -> Turn? {
        let key = Data(threadID.utf8)
        guard !threadID.isEmpty, !botID.isEmpty, turns[key] == nil else { return nil }
        let identity = UUID()
        let lifetime = NativeApprovalAuthorization()
        let gates = NativeApprovalAuthorization.ordered([lifetime, authorization, deviceAuthorization].compactMap { $0 })
        guard gates.allSatisfy(\.isAuthorized) else { return nil }
        turns[key] = identity
        return Turn(broker: self, identity: identity, lifetime: lifetime, gates: gates,
                    threadID: threadID, botID: botID, generation: generation, isWindow: isWindow)
    }

    public func closeTurn(_ turn: Turn) {
        let key = Data(turn.threadID.utf8)
        guard turns[key] == turn.identity else { return }
        turn.lifetime.invalidate()
        turns.removeValue(forKey: key)
        let requestIDs = waiting.values.filter {
            $0.request.threadID.utf8.elementsEqual(turn.threadID.utf8)
        }.map(\.request.id)
        for requestID in requestIDs { expire(requestID) }
    }

    /// Authentication and account scope belong to the calling surface.
    /// An accepted decision claims the one live request for this thread.
    public func respond(threadID: String, requestID: String, generation: UUID? = nil, decision: Decision) -> Bool {
        respond(threadID: threadID, requestID: requestID, generation: generation, decision: decision, authorization: nil)
    }

    func respond(
        threadID: String, requestID: String, generation: UUID?, decision: Decision,
        authorization: NativeApprovalAuthorization?
    ) -> Bool {
        respond(threadID: threadID, requestID: requestID, generation: generation, reply: .permission(decision),
                authorization: authorization)
    }

    func answer(
        threadID: String, requestID: String, generation: UUID, choice: String,
        authorization: NativeApprovalAuthorization?
    ) -> Bool {
        respond(threadID: threadID, requestID: requestID, generation: generation, reply: .answer(choice),
                authorization: authorization)
    }

    func respondAndWaitForDelivery(
        threadID: String, requestID: String, generation: UUID, decision: Decision,
        authorization: NativeApprovalAuthorization?
    ) async -> Bool {
        await respondAndWaitForDelivery(threadID: threadID, requestID: requestID, generation: generation,
                                        reply: .permission(decision), authorization: authorization)
    }

    func answerAndWaitForDelivery(
        threadID: String, requestID: String, generation: UUID, choice: String,
        authorization: NativeApprovalAuthorization?
    ) async -> Bool {
        await respondAndWaitForDelivery(threadID: threadID, requestID: requestID, generation: generation,
                                        reply: .answer(choice), authorization: authorization)
    }

    private func respondAndWaitForDelivery(
        threadID: String, requestID: String, generation: UUID, reply: Reply,
        authorization: NativeApprovalAuthorization?
    ) async -> Bool {
        guard delivering < 64 else { return false }
        let delivery = NativeApprovalDelivery()
        guard let request = waiting[requestID]?.request,
              respond(threadID: threadID, requestID: requestID, generation: generation, reply: reply,
                      authorization: authorization, delivery: delivery) else { return false }
        delivering += 1
        defer { delivering -= 1 }
        let delivered = await delivery.wait()
        publishSettlement(request, reply: delivered ? reply : nil)
        return delivered
    }

    private func respond(
        threadID: String, requestID: String, generation: UUID?, reply: Reply,
        authorization: NativeApprovalAuthorization?, delivery: NativeApprovalDelivery? = nil
    ) -> Bool {
        guard !Task.isCancelled, let pending = waiting[requestID],
              pending.request.threadID.utf8.elementsEqual(threadID.utf8),
              generation == nil || generation == pending.request.generation else { return false }
        guard ContinuousClock.now < pending.deadline else { expire(requestID); return false }
        switch (pending.request.kind, reply) {
        case (.approval, .permission):
            break
        case (.question(let question), .answer(let answer)):
            guard question.choices.contains(where: { $0.label.utf8.elementsEqual(answer.utf8) }) else { return false }
        default:
            return false
        }
        let gates = NativeApprovalAuthorization.ordered(pending.gates + [authorization].compactMap { $0 })
        let claimed = NativeApprovalAuthorization.commitIfAuthorized(gates, delivery: delivery) {
            settle(requestID, claim: Claim(reply: reply, delivery: delivery))
        }
        if !claimed, pending.gates.contains(where: { !$0.isAuthorized }) { expire(requestID) }
        return claimed
    }

    public func pendingRequests() -> [Request] {
        pendingSnapshot().requests
    }

    func pendingSnapshot() -> (requests: [Request], revision: UInt64) {
        let now = ContinuousClock.now
        let expired = waiting.values.filter { request in
            now >= request.deadline || request.gates.contains(where: { !$0.isAuthorized })
        }
            .map(\.request.id)
        for id in expired { expire(id) }
        return (waiting.values.map(\.request), revision)
    }

    public func observation() -> (pending: [Request], events: AsyncStream<Event>) {
        let id = UUID()
        let (events, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(256))
        observers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return (pendingRequests(), events)
    }

    private func request(
        in turn: Turn, kind: Request.Kind, providerGate: NativeApprovalAuthorization?,
        onOpened: (@Sendable () -> Void)? = nil
    ) async -> Claim? {
        let key = Data(turn.threadID.utf8)
        guard !Task.isCancelled, turns[key] == turn.identity,
              !observers.isEmpty, timeout > .zero, waiting.count < 64 else { return nil }
        let id = UUID().uuidString.lowercased()
        let gates = NativeApprovalAuthorization.ordered(turn.gates + [providerGate].compactMap { $0 })
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled, turns[key] == turn.identity,
                      !observers.isEmpty, waiting.count < 64 else {
                    continuation.resume(returning: nil)
                    return
                }
                func register() -> Bool {
                    if turn.isWindow, NativeWindowApprovalAttempt.current?.present() != true { return false }
                    revision &+= 1
                    let request = Request(
                        id: id, threadID: turn.threadID, botID: turn.botID, generation: turn.generation,
                        kind: kind,
                        openedAt: Date().timeIntervalSince1970 * 1_000
                    )
                    let deadline = ContinuousClock.now.advanced(by: timeout)
                    let timeout = Task { [weak self] in
                        do { try await Task.sleep(until: deadline, clock: .continuous) }
                        catch { return }
                        await self?.expire(id)
                    }
                    waiting[id] = Pending(
                        request: request, continuation: continuation, gates: gates,
                        deadline: deadline, timeout: timeout
                    )
                    publish(.opened(request))
                    return true
                }
                if NativeApprovalAuthorization.commitIfAuthorized(gates, register) {
                    onOpened?()
                } else {
                    continuation.resume(returning: nil)
                }
            }
        } onCancel: {
            Task { await self.expire(id) }
        }
    }

    private func expire(_ id: String) { _ = settle(id, claim: nil) }

    private func settle(_ id: String, claim: Claim?) -> Bool {
        guard let pending = waiting.removeValue(forKey: id) else { return false }
        revision &+= 1
        pending.timeout.cancel()
        if claim?.delivery == nil { publishSettlement(pending.request, reply: claim?.reply) }
        pending.continuation.resume(returning: claim)
        return true
    }

    private func publishSettlement(_ request: Request, reply: Reply?) {
        switch (request.kind, reply) {
        case (.approval, .permission(let decision)?):
            publish(.settled(request, decision))
        case (.question, .answer(let choice)?):
            publish(.questionSettled(request, choice))
        case (.approval, _):
            publish(.settled(request, nil))
        case (.question, _):
            publish(.questionSettled(request, nil))
        }
    }

    private func publish(_ event: Event) {
        for observer in observers.values { observer.yield(event) }
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
        if observers.isEmpty {
            for requestID in Array(waiting.keys) { expire(requestID) }
        }
    }
}

/// One reply can be claimed, but only a successful stdin write completes it.
private final class NativeApprovalDelivery: @unchecked Sendable {
    let validity = NativeCodexQuestionValidity()
    private let lock = NSLock()
    private let stream: AsyncStream<Bool>
    private let continuation: AsyncStream<Bool>.Continuation
    private var result: Bool?

    init() {
        let channel = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingOldest(1))
        stream = channel.stream
        continuation = channel.continuation
    }

    func finish(_ delivered: Bool) {
        lock.withLock {
            guard result == nil else { return }
            if !delivered { validity.invalidate() }
            result = delivered
            continuation.yield(delivered)
            continuation.finish()
        }
    }

    func wait() async -> Bool {
        let timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) }
            catch { return }
            self?.finish(false)
        }
        defer { timeout.cancel() }
        return await withTaskCancellationHandler {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next() ?? false
        } onCancel: {
            self.finish(false)
        }
    }
}

/// Linearizes a broker claim with device revocation or provider request closure.
/// The broker holds the gate only while registering or claiming a request.
final class NativeApprovalAuthorization: @unchecked Sendable {
    private struct WeakDelivery { weak var value: NativeApprovalDelivery? }
    private let lock = NSLock()
    private var authorized = true
    private var deliveries: [WeakDelivery] = []

    var isAuthorized: Bool { lock.withLock { authorized } }

    static func ordered(_ gates: [NativeApprovalAuthorization]) -> [NativeApprovalAuthorization] {
        var seen: Set<ObjectIdentifier> = []
        return gates.filter { seen.insert(ObjectIdentifier($0)).inserted }.sorted {
            UInt(bitPattern: ObjectIdentifier($0)) < UInt(bitPattern: ObjectIdentifier($1))
        }
    }

    fileprivate static func commitIfAuthorized(
        _ gates: [NativeApprovalAuthorization], delivery: NativeApprovalDelivery? = nil,
        _ commit: () -> Bool
    ) -> Bool {
        func lockGate(_ index: Int) -> Bool {
            guard index < gates.count else { return commit() }
            let gate = gates[index]
            return gate.lock.withLock {
                guard gate.authorized, lockGate(index + 1) else { return false }
                if let delivery {
                    gate.deliveries.removeAll { $0.value == nil }
                    gate.deliveries.append(WeakDelivery(value: delivery))
                }
                return true
            }
        }
        return lockGate(0)
    }

    func revoke(ifPersisted persist: () -> Bool) -> Bool {
        lock.withLock {
            guard persist() else { return false }
            invalidateLocked()
            return true
        }
    }

    static func whileAuthorized(_ gates: [NativeApprovalAuthorization], _ action: () -> Void) -> Bool {
        commitIfAuthorized(ordered(gates)) {
            action()
            return true
        }
    }

    func whileAuthorized(_ action: () -> Void) -> Bool {
        lock.withLock {
            guard authorized else { return false }
            action()
            return true
        }
    }

    func invalidate() {
        lock.withLock { invalidateLocked() }
    }

    private func invalidateLocked() {
        authorized = false
        for delivery in deliveries { delivery.value?.validity.invalidate() }
        deliveries.removeAll()
    }
}

/// Retains the original JSON-RPC ID type across a suspended decision.
enum NativeApprovalWireID: Hashable, Sendable {
    case integer(Int)
    case string(Data)

    init?(_ value: Any?) {
        if let text = value as? String, !text.isEmpty, text.utf8.count <= 512 { self = .string(Data(text.utf8)) }
        else if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                let integer = number as? Int { self = .integer(integer) }
        else { return nil }
    }

    var jsonValue: Any {
        switch self {
        case .integer(let number): return number
        case .string(let bytes): return String(decoding: bytes, as: UTF8.self)
        }
    }
}
