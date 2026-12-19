#if os(macOS)
import Foundation

public struct MacConversationStep: Identifiable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case input, reply, tool, reasoning, context, error, turn
    }

    public enum Status: String, Sendable {
        case done, failed, running, unknown
    }

    public let id: String
    public let at: Date
    public let title: String
    public let detail: String
    public let kind: Kind
    public let status: Status
    public let durationMs: Int?
    public let turnID: String?
    public let itemID: String?
    public let inputTokens: Int?
    public let outputTokens: Int?

    fileprivate init(
        id: String, at: Date, title: String, detail: String = "", kind: Kind, status: Status,
        durationMs: Int? = nil, turnID: String? = nil, itemID: String? = nil,
        inputTokens: Int? = nil, outputTokens: Int? = nil
    ) {
        self.id = id
        self.at = at
        self.title = title
        self.detail = detail
        self.kind = kind
        self.status = status
        self.durationMs = durationMs
        self.turnID = turnID
        self.itemID = itemID
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
    }
}

public struct MacConversationTimeline: Sendable {
    public let steps: [MacConversationStep]
    public let incomplete: Bool

    public init(messages: [Message], page: MacStepPage?, isWorking: Bool) {
        let transcript = Self.transcriptSteps(messages, includeBot: page == nil)
        guard let page else {
            steps = Self.inTimeOrder(transcript, date: \.at)
            incomplete = false
            return
        }

        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let wholeSecond = Date.ISO8601FormatStyle()
        var counts: [String: Int] = [:]
        let stamped = page.events.compactMap { event -> StampedEvent? in
            guard let at = (try? fractional.parse(event.createdAt)) ?? (try? wholeSecond.parse(event.createdAt))
            else { return nil }
            return StampedEvent(event: event, at: at, id: Self.occurrenceID("event:\(event.eventId)", counts: &counts))
        }
        let events = Self.inTimeOrder(stamped, date: \.at)
        let pairing = Pairing(events)
        var reasoningShown = Set<Key>()
        let projected = events.indices.compactMap { index -> MacConversationStep? in
            let stamp = events[index]
            let turnAmbiguous = stamp.turn.map { pairing.ambiguous.contains($0) } ?? false
            let end = turnAmbiguous ? nil : pairing.endsByStart[index].map { events[$0] }
            let itemAmbiguous = stamp.pair.map { pairing.ambiguous.contains($0) } ?? false
            let hasToolIdentity = stamp.event.itemType != "tool" || stamp.reference != nil
            let running = isWorking && !turnAmbiguous && !itemAmbiguous && hasToolIdentity
                && pairing.isActive(stamp.turn, at: index)
            if stamp.event.itemType == "reasoning", let turn = stamp.turn {
                let key = Key(thread: turn.thread, turn: turn.turn, item: stamp.event.itemId, type: "reasoning")
                if stamp.event.type == "item.completed" {
                    reasoningShown.remove(key)
                } else if stamp.event.type == "item.updated", !reasoningShown.insert(key).inserted {
                    return nil
                } else if stamp.event.type == "item.started" {
                    reasoningShown.insert(key)
                }
            }
            if !turnAmbiguous && pairing.matchedEnds.contains(index) { return nil }
            return Self.runtimeStep(
                stamp, end: end, running: running,
                canReadDetails: !turnAmbiguous && stamp.reference.map { pairing.itemLifecycles[$0] == 1 } == true
            )
        }
        steps = Self.inTimeOrder(transcript + projected, date: \.at)
        // The disk count includes excluded content deltas.
        incomplete = page.older || stamped.count != page.events.count || pairing.hasGaps
    }

    private struct Key: Hashable {
        let thread: String
        let turn: String
        var item: String? = nil
        var type: String? = nil

        static func == (left: Self, right: Self) -> Bool {
            left.thread.utf8.elementsEqual(right.thread.utf8)
                && left.turn.utf8.elementsEqual(right.turn.utf8)
                && left.item.map { Data($0.utf8) } == right.item.map { Data($0.utf8) }
                && left.type == right.type
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(Data(thread.utf8))
            hasher.combine(Data(turn.utf8))
            hasher.combine(item.map { Data($0.utf8) })
            hasher.combine(type)
        }
    }

    private struct StampedEvent {
        let event: MacStepEvent
        let at: Date
        let id: String

        var turn: Key? {
            guard let id = event.turnId, !id.isEmpty else { return nil }
            return Key(thread: event.threadId, turn: id)
        }

        var reference: Key? {
            guard var key = turn, let id = event.itemId, !id.isEmpty else { return nil }
            key.item = id
            return key
        }

        var pair: Key? {
            switch event.type {
            case "turn.started", "turn.completed":
                return turn
            case "item.started", "item.completed":
                guard var key = reference, let kind = event.itemType, kind == "tool" || kind == "reasoning"
                else { return nil }
                key.type = kind
                return key
            default:
                return nil
            }
        }
    }

    private struct Pairing {
        var endsByStart: [Int: Int] = [:]
        var matchedEnds = Set<Int>()
        var ambiguous = Set<Key>()
        var itemLifecycles: [Key: Int] = [:]
        var hasGaps = false

        private var activeTurn: Key?
        private var activeStart: Int?

        init(_ events: [StampedEvent]) {
            var pending: [Key: Int] = [:]
            var uniqueStarts: [Key: Int] = [:]
            var turnsStarted = Set<Key>()
            var lastTerminals: [Key: Int] = [:]
            var lastStart: Int?
            var lastUnscopedTerminal: Int?

            for (index, stamp) in events.enumerated() {
                let type = stamp.event.type
                if type == "turn.started" {
                    lastStart = index
                    if let turn = stamp.turn { turnsStarted.insert(turn) }
                } else if type == "turn.completed" {
                    if let turn = stamp.turn {
                        lastTerminals[turn] = index
                    } else {
                        lastUnscopedTerminal = index
                    }
                }
                if type == "context.injected", let reference = stamp.reference {
                    itemLifecycles[reference, default: 0] += 1
                }
                guard let key = stamp.pair else { continue }
                let outstanding = pending[key, default: 0]
                if type.hasSuffix(".started") {
                    pending[key] = outstanding + 1
                    if outstanding == 0 {
                        uniqueStarts[key] = index
                    } else {
                        // Overlapping starts give no evidence of which occurrence ended.
                        uniqueStarts[key] = nil
                        ambiguous.insert(key)
                    }
                } else {
                    if outstanding > 0 { pending[key] = outstanding - 1 }
                    if outstanding == 1, let start = uniqueStarts.removeValue(forKey: key) {
                        endsByStart[start] = index
                        matchedEnds.insert(index)
                        continue
                    }
                    hasGaps = true
                }
                if key.item != nil, let reference = stamp.reference {
                    itemLifecycles[reference, default: 0] += 1
                }
            }

            hasGaps = hasGaps || !ambiguous.isEmpty || events.contains { stamp in
                let type = stamp.event.type
                guard type == "turn.completed" || type.hasPrefix("item.") else { return false }
                guard let turn = stamp.turn else { return type == "turn.completed" }
                return !turnsStarted.contains(turn) || ambiguous.contains(turn)
            }
            if let lastStart {
                let turn = events[lastStart].turn
                let terminal = turn == nil ? lastUnscopedTerminal : turn.flatMap { lastTerminals[$0] }
                guard (terminal ?? -1) <= lastStart else { return }
                activeStart = lastStart
                activeTurn = turn
            } else if let latest = events.last(where: {
                $0.event.type.hasPrefix("item.") || $0.event.type == "turn.completed"
            }), latest.event.type.hasPrefix("item."), let turn = latest.turn, lastTerminals[turn] == nil {
                activeTurn = turn
            }
        }

        func isActive(_ turn: Key?, at index: Int) -> Bool {
            if let turn, turn == activeTurn { return index >= (activeStart ?? 0) }
            return turn == nil && index == activeStart
        }
    }

    private static func runtimeStep(
        _ stamp: StampedEvent, end: StampedEvent?, running: Bool, canReadDetails: Bool
    ) -> MacConversationStep? {
        let event = stamp.event
        let settled = end?.event ?? event
        let duration = end.flatMap { Int(exactly: ($0.at.timeIntervalSince(stamp.at) * 1_000).rounded()) }
        let openStatus: MacConversationStep.Status = running ? .running : .unknown
        let kind: MacConversationStep.Kind
        let status: MacConversationStep.Status
        let title: String
        let detail: String
        var itemID: String?
        var inputTokens: Int?
        var outputTokens: Int?

        switch (event.type, event.itemType) {
        case ("turn.started", _), ("turn.completed", _):
            kind = .turn
            let finished = settled.type == "turn.completed"
            let stopped = ["cancelled", "interrupted"].contains(settled.stopReason ?? "")
            status = stopped ? .unknown : finished ? outcome(settled.ok) : openStatus
            title = stopped ? "Turn Stopped" : "Turn"
            detail = stopped ? "" : compact(settled.stopReason) ?? ""
            if finished {
                inputTokens = settled.usage?.input
                outputTokens = settled.usage?.output
            }
        case ("item.started", "tool"), ("item.completed", "tool"):
            kind = .tool
            status = settled.type == "item.completed" ? outcome(settled.ok) : openStatus
            title = compact(settled.title, limit: 100) ?? compact(event.title, limit: 100) ?? "Tool"
            detail = [compact(event.target), compact(settled.detail)].compactMap { $0 }.joined(separator: "\n")
            itemID = canReadDetails ? event.itemId : nil
        case ("item.started", "reasoning"), ("item.updated", "reasoning"), ("item.completed", "reasoning"):
            kind = .reasoning
            status = settled.type == "item.completed" ? outcome(settled.ok) : openStatus
            title = "Reasoning"
            detail = ""
        case ("item.completed", "assistant_text"):
            guard let text = transcriptText(event.text) else { return nil }
            kind = .reply
            status = .done
            title = "Reply"
            detail = text
        case ("runtime.error", _):
            kind = .error
            status = .failed
            title = "Error"
            detail = compact(event.message) ?? ""
        case ("context.injected", _):
            kind = .context
            status = .done
            title = switch event.source {
            case "memory": "Memory"
            case "skill": "Skill"
            case "playbook": "Playbook"
            case "automation": "Automation"
            case "mention": "Mention"
            case "handoff": "Handoff"
            case "rewind": "Rewind"
            case "reply": "Reply Quote"
            case "continuation": "Continuation"
            case "compression": "Context Compression"
            default: "Context"
            }
            detail = compact(event.preview) ?? ""
            itemID = canReadDetails ? event.itemId : nil
        case ("request.opened", _), ("request.resolved", _), ("turn.retrying", _), ("runtime.notice", _):
            kind = .context
            status = .done
            title = switch event.type {
            case "request.opened": "Request Opened"
            case "request.resolved": "Request Resolved"
            case "turn.retrying": "Retrying"
            default: "Notice"
            }
            detail = compact(event.message) ?? ""
        default:
            return nil
        }

        return MacConversationStep(
            id: stamp.id, at: stamp.at, title: title, detail: detail, kind: kind, status: status,
            durationMs: duration, turnID: stamp.turn?.turn, itemID: itemID,
            inputTokens: inputTokens, outputTokens: outputTokens
        )
    }

    private static func transcriptSteps(_ messages: [Message], includeBot: Bool) -> [MacConversationStep] {
        var counts: [String: Int] = [:]
        return messages.compactMap { message in
            guard message.queued != true, message.at.isFinite, includeBot || message.role != .bot else { return nil }
            let id = occurrenceID("message:\(message.id)", counts: &counts)
            if message.kind == .text, let text = transcriptText(message.text ?? message.recording?.transcript) {
                let label: (MacConversationStep.Kind, String) = switch message.role {
                case .user: (.input, "You")
                case .system: (.context, systemTitle(message.automationSource))
                case .bot: (.reply, "Reply")
                }
                return MacConversationStep(
                    id: id, at: message.date, title: label.1, detail: text, kind: label.0, status: .done,
                    durationMs: message.replyTiming?.elapsedMS
                )
            }
            if includeBot, message.kind == .activity, let tool = message.tool {
                return MacConversationStep(
                    id: id, at: message.date, title: compact(tool.name, limit: 100) ?? "Tool",
                    kind: .tool, status: outcome(tool.ok),
                    durationMs: tool.durationMs.flatMap { $0 >= 0 ? $0 : nil }
                )
            }
            return nil
        }
    }

    private static func outcome(_ ok: Bool?) -> MacConversationStep.Status {
        switch ok {
        case true?: .done
        case false?: .failed
        case nil: .unknown
        }
    }

    private static func systemTitle(_ source: String?) -> String {
        switch source {
        case "schedule": "Routine"
        case "manual": "Manual Run"
        case "webhook": "Webhook"
        case "resource": "Resource Trigger"
        case "delegation": "Delegation"
        case "imessage": "iMessage"
        case "job": "Background Job"
        default: "System Message"
        }
    }

    private static func transcriptText(_ text: String?) -> String? {
        guard let text, text.contains("<attached-") else { return compact(text) }
        let parts = ChatAttachments.split(text)
        var lines = [parts.display]
        if !parts.images.isEmpty { lines.append("[Image Attachment]") }
        if !parts.files.isEmpty { lines.append("[File Attachment]") }
        return compact(lines.joined(separator: " "))
    }

    private static func compact(_ value: String?, limit: Int = 400) -> String? {
        guard let value else { return nil }
        let flat = Redact.redactSecretsInText(value).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !flat.isEmpty else { return nil }
        return flat.count <= limit ? flat : String(flat.prefix(limit - 1)) + "…"
    }

    private static func inTimeOrder<T>(_ values: [T], date: KeyPath<T, Date>) -> [T] {
        values.enumerated().sorted { left, right in
            let a = left.element[keyPath: date]
            let b = right.element[keyPath: date]
            return a == b ? left.offset < right.offset : a < b
        }.map(\.element)
    }

    private static func occurrenceID(_ base: String, counts: inout [String: Int]) -> String {
        let encoded = Data(base.utf8).base64EncodedString()
        let next = counts[encoded, default: 0]
        counts[encoded] = next + 1
        return "\(encoded):\(next)"
    }
}
#endif
