import CoreFoundation
import Foundation

/// The display and choices for a question owned by one native Mac turn.
public struct NativeCodexPresetQuestion: Identifiable, Sendable {
    public struct Choice: Sendable {
        public let label: String
        public let detail: String
    }

    public let id: UUID
    public let title: String
    public let prompt: String
    public let choices: [Choice]
}

/// An in-memory channel shared by one native Mac send and its dispatcher.
/// Provider identifiers never enter its UI updates or a companion frame.
public actor NativeMacPresetQuestions {
    enum Outcome: Sendable {
        case selected(String)
        case timedOut
        case unavailable
    }

    private struct Pending {
        let question: NativeCodexPresetQuestion
        let attempt: UUID
        let valid: NativeCodexQuestionValidity
        let deadline: ContinuousClock.Instant
        let timeout: Task<Void, Never>
        let reply: CheckedContinuation<Outcome, Never>
    }

    private struct BrokerCard {
        let question: NativeCodexPresetQuestion
        let answer: @Sendable (String) async -> Bool
    }

    public nonisolated let updates: AsyncStream<NativeCodexPresetQuestion?>
    nonisolated let windowApprovalAuthorization = NativeApprovalAuthorization()
    private let continuation: AsyncStream<NativeCodexPresetQuestion?>.Continuation
    private let timeLimit: Duration
    private var generation: UUID?
    private var pending: Pending?
    private var validity: NativeCodexQuestionValidity?
    private var presentedAttempt: UUID?
    private var windowApprovalsBound = false
    private var brokerCards: [BrokerCard] = []
    private var closed = false

    public init() { self.init(timeLimit: .seconds(120)) }

    init(timeLimit: Duration) {
        let (updates, continuation) = AsyncStream<NativeCodexPresetQuestion?>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.updates = updates
        self.continuation = continuation
        self.timeLimit = max(.zero, min(timeLimit, .seconds(300)))
    }

    func bind(generation: UUID) -> Bool {
        guard !closed, self.generation == nil else { return false }
        self.generation = generation
        return true
    }

    func didPresent(generation: UUID, attempt: UUID) -> Bool {
        self.generation == generation && presentedAttempt == attempt
    }

    func bindWindowApprovals(generation: UUID, authorization: NativeApprovalAuthorization) -> Bool {
        guard !closed, self.generation == generation, !windowApprovalsBound,
              authorization === windowApprovalAuthorization else { return false }
        windowApprovalsBound = true
        return true
    }

    func present(_ request: NativeInteractiveApprovalBroker.Request, turn: NativeInteractiveApprovalBroker.Turn) {
        guard !closed, windowApprovalsBound, windowApprovalAuthorization.isAuthorized, generation == request.generation,
              let id = UUID(uuidString: request.id), !brokerCards.contains(where: { $0.question.id == id }) else { return }
        let question: NativeCodexPresetQuestion
        switch request.kind {
        case .approval(let tool, let description):
            question = NativeCodexPresetQuestion(
                id: id, title: "Approval Required", prompt: description.isEmpty ? tool : description,
                choices: [.init(label: "Allow Once", detail: ""), .init(label: "Deny", detail: "")]
            )
        case .question(let offered):
            question = NativeCodexPresetQuestion(
                id: id, title: offered.title, prompt: offered.prompt,
                choices: offered.choices.map { .init(label: $0.label, detail: $0.detail) }
            )
        }
        let wasEmpty = brokerCards.isEmpty
        brokerCards.append(BrokerCard(question: question) { choice in
            await turn.answerFromWindow(request, choice: choice)
        })
        if pending == nil, wasEmpty { continuation.yield(question) }
    }

    func dismiss(_ request: NativeInteractiveApprovalBroker.Request) {
        guard generation == request.generation, let id = UUID(uuidString: request.id),
              let index = brokerCards.firstIndex(where: { $0.question.id == id }) else { return }
        brokerCards.remove(at: index)
        if pending == nil, index == 0 { continuation.yield(brokerCards.first?.question) }
    }

    func ask(
        _ question: NativeCodexPresetQuestion, generation: UUID, attempt: UUID, valid: NativeCodexQuestionValidity,
        onPresented: @escaping @Sendable () -> Void
    ) async -> Outcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                let didPresent = valid.present {
                    guard !Task.isCancelled, !closed, self.generation == generation, presentedAttempt == nil else { return false }
                    let deadline = ContinuousClock.now + timeLimit
                    let timeout = Task {
                        do { try await ContinuousClock().sleep(until: deadline) } catch { return }
                        self.expire(id: question.id, attempt: attempt, outcome: .timedOut)
                    }
                    presentedAttempt = attempt
                    validity = valid
                    pending = Pending(question: question, attempt: attempt, valid: valid, deadline: deadline,
                                      timeout: timeout, reply: reply)
                    onPresented()
                    continuation.yield(question)
                    return true
                }
                if !didPresent { reply.resume(returning: .unavailable) }
            }
        } onCancel: {
            Task { await self.expire(id: question.id, attempt: attempt, outcome: .unavailable) }
        }
    }

    /// Resolves the card once, using the exact bytes the provider offered.
    public func answer(questionID: UUID, choice: String) async -> Bool {
        guard !Task.isCancelled, !closed else { return false }
        guard let pending else {
            guard let card = brokerCards.first, card.question.id == questionID else { return false }
            return await card.answer(choice)
        }
        guard pending.question.id == questionID else { return false }
        return pending.valid.ifActive {
            guard ContinuousClock.now < pending.deadline,
                  let label = pending.question.choices.first(where: { $0.label.utf8.elementsEqual(choice.utf8) })?.label
            else { return false }
            settle(pending, outcome: .selected(label))
            return true
        }
    }

    /// Blocks new approval claims and claimed writes synchronously at the window's Stop action.
    public nonisolated func invalidateWindowApprovals() {
        windowApprovalAuthorization.invalidate()
    }

    public func close() {
        guard !closed else { return }
        closed = true
        invalidateWindowApprovals()
        brokerCards.removeAll()
        // Settle first: settling resumes the reply path, which still needs
        // the validity active to answer the provider; invalidating first
        // would leave the request unanswered until the app server exits.
        if let pending { settle(pending, outcome: .unavailable) }
        validity?.invalidate()
        continuation.finish()
    }

    private func expire(id: UUID, attempt: UUID, outcome: Outcome) {
        guard let pending, pending.question.id == id, pending.attempt == attempt else { return }
        settle(pending, outcome: outcome)
    }

    private func settle(_ waiting: Pending, outcome: Outcome) {
        pending = nil
        waiting.timeout.cancel()
        continuation.yield(brokerCards.first?.question)
        waiting.reply.resume(returning: outcome)
    }
}

/// The local Mac entrance grants the capability only to its exact stored bot
/// conversation. The dispatcher then binds it to the turn it actually owns.
struct NativeCodexPresetScope: Sendable {
    @TaskLocal static var current: Self?

    let questions: NativeMacPresetQuestions
    let threadId: String
    let botId: String
    var generation: UUID?
    var attempt: UUID?

    func matches(_ input: TurnInput) -> Bool {
        threadId.utf8.elementsEqual(input.threadId.utf8) && botId.utf8.elementsEqual(input.botId.utf8)
    }
}

/// Synchronizes provider-side withdrawal with a Mac-side answer claim.
final class NativeCodexQuestionValidity: @unchecked Sendable {
    private let lock = NSLock()
    private var active = true
    private var presented = false

    var wasPresented: Bool { lock.withLock { presented } }

    func present(_ action: () -> Bool) -> Bool {
        lock.withLock {
            guard active, action() else { return false }
            presented = true
            return true
        }
    }

    func ifActive(_ action: () -> Bool) -> Bool { lock.withLock { active && action() } }

    func whileActive<Result>(_ action: () throws -> Result) throws -> Result {
        try lock.withLock {
            guard active else { throw CancellationError() }
            try Task.checkCancellation()
            return try action()
        }
    }

    func invalidate() { lock.withLock { active = false } }
}

/// A scoped response remains revocable before each nonblocking stdin write.
enum NativeCodexQuestionWrite {
    @TaskLocal static var validity: NativeCodexQuestionValidity?
    @TaskLocal static var requiresNonblockingStdin = false

    static func checkIfScoped() throws {
        try whileValid {}
    }

    static func whileValid<Result>(_ write: () throws -> Result) throws -> Result {
        guard let validity else { return try write() }
        return try validity.whileActive(write)
    }
}

struct CodexPresetInput: Sendable {
    let wireId: CodexPresetWireID
    let providerQuestionId: String
    let question: NativeCodexPresetQuestion

    init?(wireId: CodexPresetWireID, params: [String: Any]) {
        guard let questions = params["questions"] as? [[String: Any]], questions.count == 1,
              let fields = questions.first,
              let providerQuestionId = Self.identifier(fields["id"]),
              Self.boolean(fields["isOther"], equals: true),
              Self.boolean(fields["isSecret"], equals: false),
              let header = Self.displayText(fields["header"], limit: 512),
              let prompt = Self.displayText(fields["question"], limit: 4_096),
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let options = fields["options"] as? [[String: Any]], (1...8).contains(options.count)
        else { return nil }

        let choices = options.compactMap { option -> NativeCodexPresetQuestion.Choice? in
            guard let label = Self.identifier(option["label"]),
                  let detail = Self.displayText(option["description"], limit: 1_024) else { return nil }
            return .init(label: label, detail: detail)
        }
        guard choices.count == options.count, Set(choices.map(\.label)).count == choices.count else { return nil }

        self.wireId = wireId
        self.providerQuestionId = providerQuestionId
        question = .init(id: UUID(), title: header, prompt: prompt, choices: choices)
    }

    private static func boolean(_ field: Any?, equals value: Bool) -> Bool {
        guard let number = field as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue == value
    }

    private static func identifier(_ field: Any?) -> String? {
        guard let value = field as? String, value.utf8.count <= 512,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              value.utf8.elementsEqual(Redact.redactSecretsInText(value).utf8) else { return nil }
        return value
    }

    private static let disallowedDisplayCharacters = CharacterSet.controlCharacters.union(.newlines)
        .subtracting(CharacterSet(charactersIn: "\t\n"))

    private static func displayText(_ field: Any?, limit: Int) -> String? {
        guard let text = field as? String, text.utf8.count <= limit,
              !text.unicodeScalars.contains(where: disallowedDisplayCharacters.contains) else { return nil }
        let redacted = Redact.redactSecretsInText(text)
        return redacted.utf8.count <= limit ? redacted : nil
    }
}

/// Keep numeric and string JSON-RPC IDs distinct, including the exact UTF-8 of string IDs.
enum CodexPresetWireID: Hashable, Sendable {
    case integer(Int)
    case string(Data)

    init?(_ raw: Any?) {
        if let text = raw as? String, !text.isEmpty, text.utf8.count <= 512 {
            self = .string(Data(text.utf8))
        } else if let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = number as? Int {
            self = .integer(integer)
        } else {
            return nil
        }
    }

    var jsonValue: Any {
        switch self {
        case .integer(let number): return number
        case .string(let bytes): return String(decoding: bytes, as: UTF8.self)
        }
    }
}
