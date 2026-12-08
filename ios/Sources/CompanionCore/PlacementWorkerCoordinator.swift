import Foundation

/// A single-lease coordinator for isolated fixtures. Its journal and executor
/// are supplied by the caller, so constructing it cannot start host work.
actor PlacementWorkerCoordinator {
    typealias Worker = PlacementWorkerClient

    enum Entry: Sendable {
        case held(Worker.Lease)
        case starting(Worker.Lease)
        case terminal(Worker.Lease, Worker.Report)
    }

    /// One worker owns this slot. Replacement must be atomic and durable
    /// before returning. Missing is nil. Unreadable or corrupt must throw.
    protocol Journal: Sendable {
        func load() throws -> Entry?
        func replace(with entry: Entry?) throws
    }

    protocol Transport: Sendable {
        var controller: Worker.Fence { get async }
        func register(capabilities: [Worker.Capability], sample: HostCapacitySample) async throws -> Worker.Fence
        func heartbeat(leases: [String], admission: Worker.Admission, sample: HostCapacitySample) async throws -> [String]
        func assignment() async throws -> Worker.Lease
        func payload(jobId: String, leaseId: String) async throws -> Worker.Payload
        func report(_ report: Worker.Report) async throws -> Worker.Fence
        func stopReceipt(jobId: String, leaseId: String) async throws -> Worker.Fence
    }

    struct Observation: Sendable {
        var sample: HostCapacitySample
        var admission: Worker.Admission
    }

    struct Exit: Sendable {
        var status: Worker.ReportStatus
        var exitCode: Int?
        var signal: String?
        var output: Worker.CommandOutput?
    }

    /// Bounded synchronous fixture effects. Start returns only after the
    /// execution exists. Poll and stop act on that same owned execution.
    protocol Execution: Sendable {
        func poll() throws -> Exit?
        func stop() throws
    }

    enum Failure: Error, Equatable {
        case revoked
        case staleFence
        case invalidSample
        case uncertainExecution
    }

    private struct Active {
        var lease: Worker.Lease
        var execution: any Execution
        var reportOutput: Bool
        var stopRequested = false
    }

    private let transport: any Transport
    private let journal: any Journal
    private let observe: @Sendable () -> Observation
    private let start: @Sendable (Worker.Lease, Worker.Payload) throws -> any Execution
    private let now: @Sendable () -> Double
    private var registeredFence: Worker.Fence?
    private var lastSampleAt: Double?
    private var active: Active?
    private var tickInProgress = false
    private var revoked = false

    init(
        transport: any Transport,
        journal: any Journal,
        observe: @escaping @Sendable () -> Observation,
        now: @escaping @Sendable () -> Double,
        start: @escaping @Sendable (Worker.Lease, Worker.Payload) throws -> any Execution
    ) {
        self.transport = transport
        self.journal = journal
        self.observe = observe
        self.now = now
        self.start = start
    }

    /// Permanently closes this instance's enrollment. An owned execution can
    /// still be stopped locally and its report remains in the journal.
    func revoke() throws {
        revoked = true
        try stopOwnedExecution()
    }

    func tick() async throws {
        guard !tickInProgress else { return }
        tickInProgress = true
        defer { tickInProgress = false }
        do {
            try await drive()
        } catch {
            registeredFence = nil
            throw error
        }
    }

    private func drive() async throws {
        if revoked { try stopOwnedExecution() }
        let entry = try journal.load()
        if let active {
            guard case .starting(let lease) = entry, active.lease == lease else { throw Failure.uncertainExecution }
            if let exit = try active.execution.poll() {
                try recordTerminal(
                    lease, exit: exit, stopped: active.stopRequested, output: active.reportOutput ? exit.output : nil
                )
                self.active = nil
            }
        } else if case .starting = entry {
            // A previous coordinator may have launched before losing its
            // handle. This fixture has no proof of ownership after restart.
            throw Failure.uncertainExecution
        }
        try checkEnabled()
        let fence = await transport.controller
        try checkEnabled()
        let current = try journal.load()
        switch current {
        case .held(let lease), .starting(let lease):
            guard lease.controller == fence else { throw Failure.staleFence }
        case .terminal, nil:
            break
        }
        if registeredFence != fence {
            let registered = try await transport.register(capabilities: [.shell, .macos], sample: sample(observe()).sample)
            try checkEnabled()
            guard registered == fence else { throw Failure.staleFence }
            registeredFence = registered
        }

        let observation = observe()
        let stops = try await heartbeat(observation, fence: fence)
        switch current {
        case .terminal(let lease, let report):
            guard lease.controller.controllerId == fence.controllerId, lease.controller.epoch <= fence.epoch else {
                throw Failure.staleFence
            }
            guard report.jobId == lease.jobId, report.leaseId == lease.leaseId else {
                throw Failure.uncertainExecution
            }
            let settlement = try await transport.report(report)
            try checkEnabled()
            guard settlement.controllerId == fence.controllerId, settlement.epoch >= fence.epoch else {
                throw Failure.staleFence
            }
            try journal.replace(with: nil)
        case .starting(let lease):
            if stops.contains(lease.leaseId) {
                try stopOwnedExecution()
                await acknowledgeStop(lease)
            }
        case .held(let lease):
            if stops.contains(lease.leaseId) {
                try await stopBeforeLaunch(lease)
            } else if observation.admission.admit {
                try await prepare(lease)
            }
        case nil:
            guard observation.admission.admit else { return }
            let lease: Worker.Lease
            do {
                lease = try await transport.assignment()
            } catch Worker.Failure.refused(status: 200) {
                return
            }
            let currentFence = await transport.controller
            try checkEnabled()
            guard lease.controller == fence, currentFence == fence else { throw Failure.staleFence }
            try journal.replace(with: .held(lease))
            try await prepare(lease)
        }
    }

    private func prepare(_ lease: Worker.Lease) async throws {
        let payload = try await transport.payload(jobId: lease.jobId, leaseId: lease.leaseId)
        let observation = observe()
        let stops = try await heartbeat(observation, fence: lease.controller)
        if stops.contains(lease.leaseId) {
            try await stopBeforeLaunch(lease)
            return
        }

        // After the last suspension, recheck local admission and cancellation.
        // The durable transition and the bounded executor call are synchronous.
        guard observation.admission.admit else { return }
        try checkEnabled()
        try journal.replace(with: .starting(lease))
        // Admission can change while a journal write is in progress.
        guard observe().admission.admit else {
            try journal.replace(with: .held(lease))
            return
        }
        if Task.isCancelled {
            try journal.replace(with: .held(lease))
            throw CancellationError()
        }
        do {
            active = Active(lease: lease, execution: try start(lease, payload), reportOutput: payload.reportOutput)
        } catch {
            // A failed launch must not leave the journal in .starting with no
            // active execution: the next drive() would read that as uncertain
            // ownership and wedge the worker on this lease forever.
            try journal.replace(with: .held(lease))
            throw error
        }
    }

    private func heartbeat(_ observation: Observation, fence: Worker.Fence) async throws -> [String] {
        try checkEnabled()
        var observation = try sample(observation)
        var leases: [String] = []
        if let active {
            observation.admission = .init(admit: false, reason: "The worker slot is occupied")
            if active.lease.controller == fence {
                leases.append(active.lease.leaseId)
            }
        }
        let pending = try await transport.heartbeat(leases: leases, admission: observation.admission, sample: observation.sample)
        let currentFence = await transport.controller
        try checkEnabled()
        guard currentFence == fence else { throw Failure.staleFence }
        return pending
    }

    private func sample(_ observation: Observation) throws -> Observation {
        var next = observation
        guard next.sample.at.isFinite else { throw Failure.invalidSample }
        if let lastSampleAt, next.sample.at <= lastSampleAt {
            next.sample.at = lastSampleAt.nextUp
        }
        guard next.sample.at.isFinite else { throw Failure.invalidSample }
        lastSampleAt = next.sample.at
        return next
    }

    private func stopOwnedExecution() throws {
        guard let execution = active?.execution, active?.stopRequested == false else { return }
        try execution.stop()
        active?.stopRequested = true
    }

    private func stopBeforeLaunch(_ lease: Worker.Lease) async throws {
        try recordTerminal(lease, exit: Exit(status: .killed), stopped: true)
        await acknowledgeStop(lease)
    }

    private func acknowledgeStop(_ lease: Worker.Lease) async {
        // Receipt is delivery evidence only. A failed receipt cannot suppress
        // an owned stop or erase a terminal record.
        _ = try? await transport.stopReceipt(jobId: lease.jobId, leaseId: lease.leaseId)
    }

    private func recordTerminal(
        _ lease: Worker.Lease, exit: Exit, stopped: Bool, output: Worker.CommandOutput? = nil
    ) throws {
        let endedAt = now()
        guard endedAt.isFinite else { throw Failure.invalidSample }
        let report = Worker.Report(
            jobId: lease.jobId, leaseId: lease.leaseId, status: stopped ? .killed : exit.status,
            exitCode: exit.exitCode, signal: exit.signal, endedAt: endedAt, output: output
        )
        try journal.replace(with: .terminal(lease, report))
    }

    private func checkEnabled() throws {
        try Task.checkCancellation()
        guard !revoked else { throw Failure.revoked }
    }
}

extension PlacementWorkerClient: PlacementWorkerCoordinator.Transport {}
