// Background jobs: a shell command a bot started with `job_start` that keeps
// running after the tool call returns.
//
// Mirrors `shared/jobs.ts` and the pill in `src/components/JobsMenu.tsx`
// (docs/plans/2026-10-01-background-jobs-and-subagents-decision.md).  The
// harness owns the process, its log and the registry; the phone shows the
// jobs of a conversation, reads a job's output on demand and Stops it, which
// the owner approved from the phone (ruling d).  Nothing here starts a job.
//
// Every field the phone does not need to draw a row is optional or defaulted,
// and the two enums fall back to `.unknown`, so a harness that adds a status
// tomorrow does not turn a `jobs` frame into a decoding failure on a phone
// from last month.
import Foundation

/// Where a job is in its life.  `stopping` is a kill in flight (SIGTERM sent,
/// SIGKILL after five seconds).  `lost` is a job the harness stopped tracking
/// because it was running when the harness shut down.
public enum JobStatus: String, Codable, Hashable, Sendable {
    case running, stopping, completed, failed, killed, lost
    case queued, dispatching
    case workerUnreachable = "worker-unreachable"
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

/// Who ended a job early.
public enum JobKilledBy: String, Codable, Hashable, Sendable {
    case model, owner, timeout, limit, system
    case unknown

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .unknown
    }
}

/// One job, as the harness's `jobs` frame and `GET /api/jobs` describe it.
/// Never carries output: that is read on demand over REST.
public struct JobSnapshot: Codable, Hashable, Identifiable, Sendable {
    /// `job_<ulid>`
    public var id: String
    public var botId: String
    public var threadId: String
    /// The command, redacted by the harness, on one line, clipped.
    public var label: String
    public var cwd: String?
    public var status: JobStatus
    public var controllerHostId: String?
    public var host: String?
    public var leaseId: String?
    public var epoch: Int?
    public var placedReason: String?
    public var queuedReason: String?
    /// The command's own exit code, when it exited on its own.
    public var exitCode: Int?
    /// The signal that ended it, when one did (`SIGTERM`, `SIGXCPU`).
    public var signal: String?
    /// Wall-clock epoch milliseconds.
    public var startedAt: Double
    public var endedAt: Double?
    public var killedBy: JobKilledBy?
    /// A short reason the status alone does not say ("CPU limit reached").
    public var reason: String?

    // The verified memory kill reason from shared/jobs.ts.
    private static let memoryLimitReason = "it exceeded its memory limit"

    private enum CodingKeys: String, CodingKey {
        case id, botId, threadId, label, cwd, status, exitCode, signal, startedAt, endedAt, killedBy, reason
        case controllerHostId, host, leaseId, epoch, placedReason, queuedReason
    }

    public init(
        id: String,
        botId: String = "",
        threadId: String,
        label: String = "",
        cwd: String? = nil,
        status: JobStatus,
        exitCode: Int? = nil,
        signal: String? = nil,
        startedAt: Double = 0,
        endedAt: Double? = nil,
        killedBy: JobKilledBy? = nil,
        reason: String? = nil,
        controllerHostId: String? = nil,
        host: String? = nil,
        leaseId: String? = nil,
        epoch: Int? = nil,
        placedReason: String? = nil,
        queuedReason: String? = nil
    ) {
        self.id = id
        self.botId = botId
        self.threadId = threadId
        self.label = label
        self.cwd = cwd
        self.status = status
        self.exitCode = exitCode
        self.signal = signal
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.killedBy = killedBy
        self.reason = reason
        self.controllerHostId = controllerHostId
        self.host = host
        self.leaseId = leaseId
        self.epoch = epoch
        self.placedReason = placedReason
        self.queuedReason = queuedReason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        threadId = try container.decode(String.self, forKey: .threadId)
        botId = try container.decodeIfPresent(String.self, forKey: .botId) ?? ""
        label = try container.decodeIfPresent(String.self, forKey: .label) ?? ""
        cwd = try container.decodeIfPresent(String.self, forKey: .cwd)
        status = try container.decodeIfPresent(JobStatus.self, forKey: .status) ?? .unknown
        exitCode = try container.decodeIfPresent(Int.self, forKey: .exitCode)
        signal = try container.decodeIfPresent(String.self, forKey: .signal)
        startedAt = try container.decodeIfPresent(Double.self, forKey: .startedAt) ?? 0
        endedAt = try container.decodeIfPresent(Double.self, forKey: .endedAt)
        killedBy = try container.decodeIfPresent(JobKilledBy.self, forKey: .killedBy)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        controllerHostId = try container.decodeIfPresent(String.self, forKey: .controllerHostId)
        host = try container.decodeIfPresent(String.self, forKey: .host)
        leaseId = try container.decodeIfPresent(String.self, forKey: .leaseId)
        epoch = try container.decodeIfPresent(Int.self, forKey: .epoch)
        placedReason = try container.decodeIfPresent(String.self, forKey: .placedReason)
        queuedReason = try container.decodeIfPresent(String.self, forKey: .queuedReason)
    }

    /// Unfinished states stay visible until the controller reports an end.
    public var isActive: Bool {
        status == .queued || status == .dispatching || status == .workerUnreachable || status == .running || status == .stopping
    }

    /// How long it has run: to `now` while it runs, to its end once it ended.
    public func elapsedMs(now: Double) -> Double {
        (endedAt ?? now) - startedAt
    }

    /// The chip beside a job.  Sentence case: it is a value, not a heading.
    public var exitChip: String {
        switch status {
        case .queued:
            return "Queued"
        case .dispatching:
            return "Dispatching"
        case .workerUnreachable:
            return "Worker unreachable"
        case .running:
            return "Running"
        case .stopping:
            return "Stopping"
        case .completed:
            return "Exited 0"
        case .failed:
            // `ulimit -t` ends a job with SIGXCPU, which a shell reports as
            // 152: the limit is the news, not the number.
            if signal == "SIGXCPU" { return "CPU limit reached" }
            if let exitCode { return "Exited \(exitCode)" }
            if let signal { return "Ended by \(signal)" }
            return "Failed"
        case .killed:
            switch killedBy {
            case .owner?: return "Killed by you"
            case .model?: return "Stopped by the bot"
            case .timeout?: return "Timed out"
            case .limit?: return reason == Self.memoryLimitReason ? "Memory limit reached" : "Output limit"
            default: return "Stopped"
            }
        case .lost:
            return "Lost after restart"
        case .unknown:
            return "Unknown"
        }
    }

    /// Whether the end counts as a failure: a crash, a lost job, or a limit
    /// the job ran into.  A Stop, by anyone, is not one.
    public var endedBadly: Bool {
        if status == .failed || status == .lost { return true }
        return status == .killed && (killedBy == .timeout || killedBy == .limit)
    }

    /// True when it ended badly within `windowMs` of `now`; the pill's dot
    /// stays red for a while after a failure.
    public func failedRecently(now: Double, windowMs: Double = JobsDisplay.failedRedMs) -> Bool {
        guard let endedAt, now - endedAt <= windowMs else { return false }
        return endedBadly
    }

    /// Why a finished job's chip is worth a second line, or nil when the chip
    /// already says it.  A Stop by you or the bot needs no explanation.
    public var shownReason: String? {
        guard let reason, !reason.isEmpty, !isActive, status != .completed else { return nil }
        if status == .killed && (killedBy == .owner || killedBy == .model) { return nil }
        return reason.prefix(1).uppercased() + reason.dropFirst()
    }
}

/// What `GET /api/jobs/:id/output` returns for the owner: the newest bytes of
/// the log, and where in the log they sit.
public struct JobOutput: Codable, Hashable, Sendable {
    public var text: String
    /// Byte offset the text starts at.
    public var from: Double
    /// Bytes cut off the front of the log to keep it small.
    public var dropped: Double

    private enum CodingKeys: String, CodingKey { case text, from, dropped }

    public init(text: String, from: Double = 0, dropped: Double = 0) {
        self.text = text
        self.from = from
        self.dropped = dropped
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        text = try container.decodeIfPresent(String.self, forKey: .text) ?? ""
        from = try container.decodeIfPresent(Double.self, forKey: .from) ?? 0
        dropped = try container.decodeIfPresent(Double.self, forKey: .dropped) ?? 0
    }

    /// Earlier output exists that this is not showing.
    public var isTruncated: Bool { from > 0 || dropped > 0 }
}

/// `{ job, output }`.  `output` is null when the harness no longer has the log.
public struct JobOutputResponse: Decodable, Sendable {
    public var job: JobSnapshot?
    public var output: JobOutput?

    private enum CodingKeys: String, CodingKey { case job, output }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        job = try? container.decodeIfPresent(JobSnapshot.self, forKey: .job)
        output = try? container.decodeIfPresent(JobOutput.self, forKey: .output)
    }
}

/// Bind both the final stop request and its receipt to the placement that
/// was displayed when the person confirmed.  Status can advance independently.
struct MacJobStopIdentity: Codable, Equatable, Sendable {
    let id: String
    let botId: String
    let threadId: String
    let label: String
    let startedAt: Double
    let controllerHostId: String?
    let host: String?
    let leaseId: String?
    let epoch: Int?

    init(_ job: JobSnapshot) {
        id = job.id
        botId = job.botId
        threadId = job.threadId
        label = job.label
        startedAt = job.startedAt
        controllerHostId = job.controllerHostId
        host = job.host
        leaseId = job.leaseId
        epoch = job.epoch
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        // Swift String equality folds canonically equivalent spellings.
        lhs.id.utf8.elementsEqual(rhs.id.utf8)
            && lhs.startedAt == rhs.startedAt && lhs.epoch == rhs.epoch
            && lhs.botId.utf8.elementsEqual(rhs.botId.utf8)
            && lhs.threadId.utf8.elementsEqual(rhs.threadId.utf8)
            && lhs.label.utf8.elementsEqual(rhs.label.utf8)
            && lhs.leaseId.map { Data($0.utf8) } == rhs.leaseId.map { Data($0.utf8) }
            && lhs.controllerHostId.map { Data($0.utf8) } == rhs.controllerHostId.map { Data($0.utf8) }
            && lhs.host.map { Data($0.utf8) } == rhs.host.map { Data($0.utf8) }
    }
}

/// A stop can be declined after earlier jobs in the same confirmation
/// were accepted.  Keep both facts without retrying an ambiguous request.
public struct MacJobStopReport: Sendable {
    public enum Failure: Equatable, Sendable {
        case changed
        case refused(String)
        case unconfirmed
    }

    public let accepted: Int
    public let failure: Failure?
    public static let stale = MacJobStopReport(accepted: 0, failure: .changed)

    public func feedback(total: Int) -> String {
        guard let failure else {
            return accepted == 1 ? "Stop requested." : "Stop requested for \(accepted) jobs."
        }
        let count = "Confirmed \(accepted) of \(total) stop requests.\u{00A0} "
        switch failure {
        case .changed:
            return count + "The selection changed.\u{00A0} Check the current jobs."
        case .refused(let reason):
            return count + reason
        case .unconfirmed:
            return count + "The host didn’t confirm the last request.\u{00A0} Check the current jobs before trying again."
        }
    }

    fileprivate static func failure(for error: Error) -> Failure {
        guard let apiError = error as? APIError, case let .status(code, message) = apiError else { return .unconfirmed }
        if code == 409 || code == 404 { return .changed }
        guard code == 422 else { return .unconfirmed }
        let cleaned = Redact.redactSecretsInText(message ?? "")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return .refused(cleaned.isEmpty ? "The host declined the stop." : String(cleaned.prefix(300)))
    }
}

/// The jobs approved in one visit to a conversation.  New arrivals never
/// enter this list, even if they start while earlier requests are in flight.
public struct MacJobStopSelection: Identifiable, Sendable {
    public let id = UUID()
    public let conversation: MacComposerTarget
    public let visit: UUID
    public let jobs: [JobSnapshot]

    public init?(conversation: MacComposerTarget, visit: UUID, jobs: [JobSnapshot]) {
        guard !jobs.isEmpty, Set(jobs.map(\.id)).count == jobs.count,
              jobs.allSatisfy({ job in
                  job.isActive && job.status != .stopping && job.endedAt == nil
                      && job.startedAt.isFinite && job.startedAt > 0 && !job.botId.isEmpty
                      && !job.threadId.isEmpty && MacJobOutputTarget(conversation: conversation, job: job) != nil
              }) else { return nil }
        self.conversation = conversation
        self.visit = visit
        self.jobs = jobs
    }

    public func isCurrent(conversation: MacComposerTarget?, visit: UUID, jobs live: [JobSnapshot]) -> Bool {
        guard conversation == self.conversation, visit == self.visit else { return false }
        let byID = Dictionary(grouping: live, by: \.id)
        return jobs.allSatisfy { expected in
            guard let found = byID[expected.id], found.count == 1, let actual = found.first else { return false }
            return Self.sameJob(expected, actual)
        }
    }

    public func stillMatches(_ expected: JobSnapshot, in live: [JobSnapshot]) -> Bool {
        let matches = live.filter { $0.id == expected.id }
        return matches.count == 1 && Self.sameJob(expected, matches[0])
    }

    public func stillMatches(_ expected: JobSnapshot, preflight: [JobSnapshot], live: [JobSnapshot]) -> Bool {
        stillMatches(expected, in: preflight) && stillMatches(expected, in: live)
    }

    private static func sameJob(_ expected: JobSnapshot, _ actual: JobSnapshot) -> Bool {
        actual.isActive && actual.status != .stopping && actual.endedAt == nil
            && MacJobStopIdentity(expected) == MacJobStopIdentity(actual)
    }

    /// Count acknowledged requests only.  The job stream reports actual exits.
    @MainActor public func submit(
        current: () -> Bool, stillRunning: (JobSnapshot) -> Bool,
        send: (JobSnapshot) async throws -> Void
    ) async -> MacJobStopReport {
        var accepted = 0
        for job in jobs {
            guard !Task.isCancelled, current(), stillRunning(job) else {
                return MacJobStopReport(accepted: accepted, failure: .changed)
            }
            do {
                try await send(job)
            } catch {
                return MacJobStopReport(accepted: accepted, failure: MacJobStopReport.failure(for: error))
            }
            accepted += 1
        }
        return MacJobStopReport(accepted: accepted, failure: nil)
    }
}

/// One job selected in a Mac window on a particular hosted connection.
public struct MacJobOutputTarget: Identifiable, Sendable {
    public let id = UUID()
    public let conversation: MacComposerTarget
    public let jobID: String
    public let label: String
    private let botID: String

    public static func validJobID(_ id: String) -> Bool {
        id.utf8.starts(with: "job_".utf8) && (14...44).contains(id.utf8.count)
            && id.utf8.dropFirst(4).allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
            }
    }

    public init?(conversation: MacComposerTarget, job: JobSnapshot) {
        if case .bot(let id) = conversation.destination, !id.utf8.elementsEqual(job.botId.utf8) { return nil }
        guard conversation.address.host != .nativeThisMac,
              job.threadId.utf8.elementsEqual(conversation.threadId.utf8),
              Self.validJobID(job.id)
        else { return nil }
        self.conversation = conversation
        jobID = job.id
        label = job.label
        botID = job.botId
    }

    public func isCurrent(conversation: MacComposerTarget?, jobs: [JobSnapshot]) -> Bool {
        self.conversation == conversation && jobs.contains(where: matches)
    }

    @MainActor
    public func read(
        whileCurrent isCurrent: () -> Bool, fetch: (String) async throws -> JobOutputResponse
    ) async throws -> JobOutput? {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        let response = try await fetch(jobID)
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        guard response.job.map(matches) == true else {
            throw APIError.transport("The computer didn’t return output for the selected job.")
        }
        return response.output
    }

    private func matches(_ job: JobSnapshot) -> Bool {
        job.id.utf8.elementsEqual(jobID.utf8) && job.threadId.utf8.elementsEqual(conversation.threadId.utf8)
            && job.botId.utf8.elementsEqual(botID.utf8)
    }
}

/// `{ jobs: [...] }` from `GET /api/jobs`.  A job the phone cannot read is
/// left out rather than failing the list.
public struct JobListResponse: Decodable, Sendable {
    public var jobs: [JobSnapshot]
    public var supportsConfirmedStop: Bool

    private struct Lossy: Decodable {
        let value: JobSnapshot?
        init(from decoder: Decoder) throws { value = try? JobSnapshot(from: decoder) }
    }

    private enum CodingKeys: String, CodingKey { case jobs, supportsConfirmedStop }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        jobs = try container.decodeIfPresent([Lossy].self, forKey: .jobs)?.compactMap(\.value) ?? []
        supportsConfirmedStop = (try? container.decode(Bool.self, forKey: .supportsConfirmedStop)) ?? false
    }
}

public enum JobsPillTone: Hashable, Sendable {
    case running, failed, idle
}

/// What the pill and its list say.  Pure, with the clock passed in, so every
/// string can be tested against the ones `JobsMenu.tsx` produces.
public enum JobsDisplay {
    /// A finished job stays in the header this long; the transcript keeps it.
    public static let recentMs: Double = 30 * 60_000
    /// The pill's dot stays red this long after a failure.
    public static let failedRedMs: Double = 5 * 60_000

    /// Sentence gap: a no-break space, then a space.
    private static let gap = "\u{00A0} "

    /// The list's footer.  True wherever the phone is connected from: a job
    /// ends when the harness that started it stops or restarts.
    public static let footer =
        "Jobs run on your computer.\(gap)They end when BotFleet's server stops: quitting the Mac app does that when the app started it, and so does an update."

    /// "4m 12s", "12s", "1h 3m".  Whole seconds; never negative.
    public static func duration(ms: Double) -> String {
        guard ms.isFinite else { return "0s" }
        let total = max(0, Int((ms / 1000).rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 { return "\(hours)h \(minutes)m" }
        if minutes > 0 { return "\(minutes)m \(seconds)s" }
        return "\(seconds)s"
    }

    /// Running first (newest start first), then finished (newest end first).
    public static func sortedForDisplay(_ jobs: [JobSnapshot]) -> [JobSnapshot] {
        jobs.sorted { a, b in
            if a.isActive != b.isActive { return a.isActive }
            if a.isActive {
                if a.startedAt != b.startedAt { return a.startedAt > b.startedAt }
            } else {
                let aEnd = a.endedAt ?? a.startedAt
                let bEnd = b.endedAt ?? b.startedAt
                if aEnd != bEnd { return aEnd > bEnd }
            }
            return a.id < b.id
        }
    }

    /// The jobs the pill counts and the list shows: every running one, and
    /// those that ended within the last half hour.
    public static func visible(_ jobs: [JobSnapshot], now: Double) -> [JobSnapshot] {
        sortedForDisplay(jobs.filter { job in
            job.isActive || (job.endedAt.map { now - $0 <= recentMs } ?? false)
        })
    }

    /// What the pill counts: running jobs when any run, else the recent
    /// finished ones.
    public static func pillCount(_ jobs: [JobSnapshot]) -> Int {
        let running = jobs.filter(\.isActive).count
        return running > 0 ? running : jobs.count
    }

    /// "2 Jobs".
    public static func pillLabel(_ jobs: [JobSnapshot]) -> String {
        let count = pillCount(jobs)
        return "\(count) \(count == 1 ? "Job" : "Jobs")"
    }

    /// What the pill's dot says, in words: "2 running, 1 failed".
    public static func pillDescription(_ jobs: [JobSnapshot], now: Double) -> String {
        let running = jobs.filter(\.isActive).count
        let failed = jobs.filter { $0.failedRecently(now: now) }.count
        let finished = jobs.count - running - failed
        var parts: [String] = []
        if running > 0 { parts.append("\(running) running") }
        if failed > 0 { parts.append("\(failed) failed") }
        if finished > 0 { parts.append("\(finished) finished") }
        return parts.joined(separator: ", ")
    }

    public static func pillTone(_ jobs: [JobSnapshot], now: Double) -> JobsPillTone {
        if jobs.contains(where: { $0.failedRecently(now: now) }) { return .failed }
        if jobs.contains(where: \.isActive) { return .running }
        return .idle
    }
}
