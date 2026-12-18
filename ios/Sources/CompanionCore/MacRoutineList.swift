import Foundation

/// A saved definition has no run state or next firing time on the native Mac.
public struct MacSavedRoutineDefinition: Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let botId: String
    public let savedEnabled: Bool
    public let schedule: RoutineSchedule?
    public let prompt: String?

    private struct LegacyPrompt: Decodable {
        let id: String
        let botId: String
        let prompt: String?
    }

    private init(record: StoredRoutineRecord, decoder: JSONDecoder) {
        id = record.id
        name = record.name
        botId = record.botId
        savedEnabled = record.enabled
        func matches(id: String, botId: String) -> Bool {
            id.utf8.elementsEqual(record.id.utf8) && botId.utf8.elementsEqual(record.botId.utf8)
        }
        let definition = record.decodedRoutine(using: decoder).flatMap {
            matches(id: $0.id, botId: $0.botId) ? $0 : nil
        }
        let storedSchedule = try? decoder.decode(RoutineSchedule.self, from: Data(record.schedule.utf8))
        schedule = storedSchedule ?? definition?.schedule
        if let definition {
            prompt = definition.prompt
        } else if let legacy = try? decoder.decode(LegacyPrompt.self, from: Data(record.rawJSON.utf8)),
                  matches(id: legacy.id, botId: legacy.botId) {
            prompt = legacy.prompt
        } else {
            prompt = nil
        }
    }

    /// Retain the identity and schedule columns even when legacy JSON cannot
    /// be decoded as a complete hosted routine.
    public static func read(from database: DatabaseService) async throws -> [Self] {
        let records = try await database.loadRoutines()
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        return records.map { Self(record: $0, decoder: decoder) }
    }
}

extension StoredRoutineRecord {
    func decodedRoutine(using decoder: JSONDecoder) -> Routine? {
        try? decoder.decode(Routine.self, from: Data(rawJSON.utf8))
    }
}

/// Keeps list replies and their loading state tied to one selected connection.
public struct MacRoutineList: Sendable {
    public struct Target: Equatable, Sendable {
        public enum Source: Equatable, Sendable { case native, harness }
        public let route: MacWindowRoute
        public let generation: UUID
        public let source: Source

        public init(route: MacWindowRoute, generation: UUID, source: Source) {
            self.route = route
            self.generation = generation
            self.source = source
        }
    }

    public struct Request: Equatable, Sendable {
        fileprivate let target: Target
        fileprivate let id = UUID()
    }

    public enum Rows: Equatable, Sendable {
        case saved([MacSavedRoutineDefinition])
        case scheduled([Routine])
    }

    public enum Result: Sendable {
        case loaded(Rows)
        case failed(String)
        case cancelled
    }

    public private(set) var target: Target?
    public private(set) var rows: Rows?
    public private(set) var runs: [RoutineRun] = []
    public private(set) var failure: String?
    public var isLoading: Bool { pending != nil }
    private var pending: Request?
    private var runIndices: [String: Int] = [:]
    private var combinedRunIDs: Set<String> = []

    public init() {}

    public mutating func begin(for target: Target) -> Request {
        if self.target != target {
            rows = nil
            runs = []
            runIndices = [:]
            combinedRunIDs = []
        }
        self.target = target
        failure = nil
        let request = Request(target: target)
        pending = request
        return request
    }

    public mutating func finish(_ request: Request, current: Target?, result: Result, runs: [RoutineRun]? = nil) {
        guard pending == request else { return }
        guard request.target == current else {
            self = Self()
            return
        }
        pending = nil
        switch (request.target.source, result) {
        case (.native, .loaded(.saved(let saved))):
            rows = .saved(saved)
        case (.harness, .loaded(.scheduled(let scheduled))):
            rows = .scheduled(Self.sorted(scheduled))
            guard let runs else { return }
            self.runs = runs.sorted {
                let first = $0.scheduledFor.isFinite ? $0.scheduledFor : -.infinity
                let second = $1.scheduledFor.isFinite ? $1.scheduledFor : -.infinity
                if first != second { return first > second }
                return $0.id.utf8.lexicographicallyPrecedes($1.id.utf8)
            }
            combinedRunIDs = Set(self.runs.compactMap(\.coalescedInto))
            // A repeated route cannot identify one row for an acknowledgement.
            runIndices = Dictionary(self.runs.enumerated().map { ($0.element.id, $0.offset) },
                                    uniquingKeysWith: { _, _ in -1 })
        case (_, .failed(let reason)):
            failure = reason
        case (_, .loaded):
            failure = "The routine list doesn’t match this connection."
        case (_, .cancelled):
            break
        }
    }

    public mutating func updateScheduled(for target: Target, _ update: (inout [Routine]) -> Void) {
        guard target.source == .harness, self.target == nil || self.target == target else { return }
        var scheduled: [Routine]
        if self.target == target, case let .scheduled(existing) = rows { scheduled = existing }
        else { scheduled = [] }
        update(&scheduled)
        self.target = target
        rows = .scheduled(Self.sorted(scheduled))
        failure = nil
        pending = nil
    }

    public func canCancel(_ run: RoutineRun, on target: Target) -> Bool {
        guard run.canCancel, run.coalescedInto == nil, !combinedRunIDs.contains(run.id),
              BotOrganize.isMessageId(run.id), run.id.utf8.count <= 128,
              run.status == "queued" || (run.threadId?.isEmpty == false && run.startedAt != nil) else { return false }
        return isCurrent(run, on: target)
    }

    public func canAcknowledge(_ run: RoutineRun, on target: Target) -> Bool {
        acknowledgementIndex(of: run, on: target) != nil
    }

    /// Apply only the acknowledgment timestamp from the receipt, after checking the row again.
    public mutating func recordAcknowledgement(_ receipt: RoutineRun, for run: RoutineRun, on target: Target) -> Bool {
        guard let seenAt = receipt.confirmedSeenAt(for: run),
              let index = acknowledgementIndex(of: run, on: target) else { return false }
        runs[index].seenAt = seenAt
        return true
    }

    private func acknowledgementIndex(of run: RoutineRun, on target: Target) -> Int? {
        guard run.needsAcknowledgement, BotOrganize.isMessageId(run.id) else { return nil }
        return currentIndex(of: run, on: target)
    }

    public func isCurrent(_ run: RoutineRun, on target: Target) -> Bool {
        currentIndex(of: run, on: target) != nil
    }

    private func currentIndex(of run: RoutineRun, on target: Target) -> Int? {
        guard target.source == .harness, self.target == target, failure == nil, !isLoading,
              let index = runIndices[run.id], runs.indices.contains(index),
              Self.sameSnapshot(runs[index], run) else { return nil }
        return index
    }

    private static func sameSnapshot(_ lhs: RoutineRun, _ rhs: RoutineRun) -> Bool {
        guard lhs == rhs else { return false }
        // Compare the selected row to the current list using exact wire spelling.
        // Swift String equality folds canonically equivalent spellings.
        func strings(_ run: RoutineRun) -> [String?] {
            [run.id, run.routineId, run.routineName, run.prompt, run.botId, run.runOn,
             run.status, run.triggerSource, run.threadId, run.output, run.error, run.coalescedInto]
        }
        return strings(lhs).elementsEqual(strings(rhs)) { left, right in
            switch (left, right) {
            case (nil, nil): true
            case (let left?, let right?): left.utf8.elementsEqual(right.utf8)
            default: false
            }
        }
    }

    private static func sorted(_ rows: [Routine]) -> [Routine] {
        rows.sorted {
            ($0.nextRunAt ?? .greatestFiniteMagnitude) < ($1.nextRunAt ?? .greatestFiniteMagnitude)
        }
    }
}
