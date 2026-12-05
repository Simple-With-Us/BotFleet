import XCTest
@testable import CompanionCore

@MainActor
final class PlacementWorkerCoordinatorTests: XCTestCase {
    func testCommitsLeaseBeforeStartingAndReplaysExactTerminalResult() async throws {
        let fixture = try Fixture()
        await fixture.transport.enableReportOutput()
        try await fixture.coordinator.tick()
        XCTAssertEqual(fixture.executor.starts, 1)
        let firstHeartbeats = await fixture.transport.heartbeats
        XCTAssertEqual(firstHeartbeats.map(\.leases), [[], []])
        XCTAssertEqual(firstHeartbeats.count, 2)
        if firstHeartbeats.count == 2 { XCTAssertLessThan(firstHeartbeats[0].at, firstHeartbeats[1].at) }

        try await fixture.coordinator.tick()
        let activeHeartbeat = await fixture.transport.heartbeats.last
        XCTAssertEqual(activeHeartbeat?.leases, ["lease-1"])
        XCTAssertEqual(activeHeartbeat?.admit, false)

        let output = Worker.CommandOutput(text: "fixture stdout\n", truncated: false)
        fixture.executor.exit = .init(status: .completed, exitCode: 0, output: output)
        await fixture.transport.dropNextReport()
        do {
            try await fixture.coordinator.tick()
            XCTFail("Expected the report acknowledgement to be lost")
        } catch Worker.Failure.transport {}
        guard case .terminal = try fixture.journal.load() else { return XCTFail("The terminal result was not durable") }

        await fixture.transport.advanceFence()
        try await fixture.coordinator.tick()
        XCTAssertNil(try fixture.journal.load())
        XCTAssertEqual(fixture.executor.starts, 1)
        let reports = await fixture.transport.reports
        XCTAssertEqual(reports.map(\.output), [output, output])
        XCTAssertEqual(reports.map(\.endedAt), [42, 42])
        XCTAssertEqual(reports.map(\.leaseId), ["lease-1", "lease-1"])
        XCTAssertEqual(reports.map(\.status.rawValue), ["completed", "completed"])
    }

    func testControllerWithoutOutputCapabilityStillSettles() async throws {
        let fixture = try Fixture()
        try await fixture.coordinator.tick()
        fixture.executor.exit = .init(
            status: .completed, exitCode: 0, output: .init(text: "fixture stdout", truncated: false)
        )
        try await fixture.coordinator.tick()
        let reports = await fixture.transport.reports
        XCTAssertEqual(reports.count, 1)
        XCTAssertNil(reports.first?.output)
        XCTAssertNil(try fixture.journal.load())
    }

    func testPendingStopBeforeStartWinsWithoutAnAcknowledgement() async throws {
        let fixture = try Fixture()
        await fixture.transport.sendStopsOnFinalHeartbeat(["older-lease", "lease-1"])
        try await fixture.coordinator.tick()
        XCTAssertEqual(fixture.executor.starts, 0)
        let receipts = await fixture.transport.receipts
        XCTAssertEqual(receipts, ["lease-1"])
        guard case .terminal(_, let report) = try fixture.journal.load() else { return XCTFail("Missing killed report") }
        XCTAssertEqual(report.status.rawValue, "killed")

        try await fixture.coordinator.tick()
        XCTAssertNil(try fixture.journal.load())
    }

    func testActiveStopUsesExactLeaseAndSurvivesReceiptFailure() async throws {
        let fixture = try Fixture()
        try await fixture.coordinator.tick()
        await fixture.transport.sendStopsOnFinalHeartbeat(["another-lease"])
        try await fixture.coordinator.tick()
        XCTAssertEqual(fixture.executor.stops, 0)
        await fixture.transport.sendStopsOnFinalHeartbeat(["lease-1"])
        try await fixture.coordinator.tick()
        XCTAssertEqual(fixture.executor.stops, 1)
        fixture.executor.exit = .init(status: .completed, exitCode: 0)
        try await fixture.coordinator.tick()
        let reports = await fixture.transport.reports
        XCTAssertEqual(reports.map(\.status.rawValue), ["killed"])
    }

    func testStartingAfterRestartNeverInvokesExecutor() async throws {
        let fixture = try Fixture()
        try fixture.journal.replace(with: .starting(fixture.lease))
        do {
            try await fixture.coordinator.tick()
            XCTFail("Expected uncertain execution to hold the worker")
        } catch Coordinator.Failure.uncertainExecution {}
        XCTAssertEqual(fixture.executor.starts, 0)
        let assignments = await fixture.transport.assignments
        XCTAssertEqual(assignments, 0)
    }

    func testJournalFailureAndFinalFenceChangeVetoStart() async throws {
        let writeFailure = try Fixture()
        writeFailure.journal.failStarting = true
        do {
            try await writeFailure.coordinator.tick()
            XCTFail("Expected journal failure")
        } catch FixtureFailure.write {}
        XCTAssertEqual(writeFailure.executor.starts, 0)

        let fenceChange = try Fixture()
        await fenceChange.transport.advanceOnFinalHeartbeat()
        do {
            try await fenceChange.coordinator.tick()
            XCTFail("Expected a stale fence")
        } catch Coordinator.Failure.staleFence {}
        XCTAssertEqual(fenceChange.executor.starts, 0)
        guard case .held = try fenceChange.journal.load() else { return XCTFail("Lost held lease") }
    }

    func testOldActiveLeaseNeverAppearsInNewFenceHeartbeat() async throws {
        let fixture = try Fixture()
        try await fixture.coordinator.tick()
        let initialCount = await fixture.transport.heartbeats.count
        await fixture.transport.advanceFence()
        do {
            try await fixture.coordinator.tick()
            XCTFail("Expected stale local lease to hold this worker")
        } catch Coordinator.Failure.staleFence {}
        let finalCount = await fixture.transport.heartbeats.count
        XCTAssertEqual(initialCount, finalCount)
        XCTAssertEqual(fixture.executor.starts, 1)
    }

    func testRevokedWorkerRetriesFailedOwnedStopOnNextTick() async throws {
        let fixture = try Fixture()
        try await fixture.coordinator.tick()
        fixture.executor.failStop = true
        do {
            try await fixture.coordinator.revoke()
            XCTFail("Expected the first owned stop to fail")
        } catch FixtureFailure.stop {}
        do {
            try await fixture.coordinator.tick()
            XCTFail("Expected the worker to stay revoked")
        } catch Coordinator.Failure.revoked {}
        XCTAssertEqual(fixture.executor.stops, 2)
        XCTAssertEqual(fixture.executor.starts, 1)
    }

    func testLateHeadroomHoldKeepsLeaseWithoutInvokingExecutor() async throws {
        let fixture = try Fixture()
        fixture.journal.holdAdmissionAfterStarting = true
        try await fixture.coordinator.tick()
        XCTAssertEqual(fixture.executor.starts, 0)
        guard case .held = try fixture.journal.load() else { return XCTFail("Lost held lease") }

        fixture.journal.holdAdmissionAfterStarting = false
        try await fixture.coordinator.tick()
        XCTAssertEqual(fixture.executor.starts, 1)
        let assignments = await fixture.transport.assignments
        XCTAssertEqual(assignments, 1)
    }

    func testRevocationDuringPayloadRequestAndOverlappingTickDoNotStart() async throws {
        let fixture = try Fixture()
        let gate = PayloadGate()
        await fixture.transport.suspendPayload(on: gate)
        let pending = Task { try await fixture.coordinator.tick() }
        await gate.waitForRequest()
        try await fixture.coordinator.tick()
        let assignments = await fixture.transport.assignments
        XCTAssertEqual(assignments, 1)
        try await fixture.coordinator.revoke()
        await gate.release()
        do {
            try await pending.value
            XCTFail("Expected the revoked worker to hold the lease")
        } catch Coordinator.Failure.revoked {}
        XCTAssertEqual(fixture.executor.starts, 0)
        guard case .held = try fixture.journal.load() else { return XCTFail("Lost held lease") }
    }
}

private typealias Coordinator = PlacementWorkerCoordinator
private typealias Worker = PlacementWorkerClient

private enum FixtureFailure: Error {
    case write, startOrdering, stop
}

private struct Fixture {
    let coordinator: Coordinator
    let transport: FixtureTransport
    let journal = FixtureJournal()
    let executor = FixtureExecutor()
    let lease: Worker.Lease

    init() throws {
        lease = try JSONDecoder().decode(Worker.Lease.self, from: Data("""
            {"controllerId":"server:11111111-1111-4111-8111-111111111111",
             "epoch":1,"jobId":"job-1","leaseId":"lease-1","host":"mac:22222222-2222-4222-8222-222222222222"}
            """.utf8))
        transport = FixtureTransport(lease: lease)
        coordinator = Coordinator(
            transport: transport, journal: journal,
            observe: { [journal] in
                var admit = true
                if journal.holdAdmissionAfterStarting, case .starting = journal.entry { admit = false }
                return .init(sample: .init(at: 1), admission: .init(admit: admit))
            },
            now: { 42 }
        ) { [journal, executor] lease, _ in
            guard case .starting(let persisted) = try journal.load(), persisted == lease else {
                throw FixtureFailure.startOrdering
            }
            executor.starts += 1
            return executor
        }
    }
}

// The coordinator owns synchronous mutable journal and executor effects.
// Tests access these fixture values only before or after the awaited tick.
private final class FixtureJournal: Coordinator.Journal, @unchecked Sendable {
    var entry: Coordinator.Entry?
    var failStarting = false
    var holdAdmissionAfterStarting = false

    func load() throws -> Coordinator.Entry? { entry }

    func replace(with entry: Coordinator.Entry?) throws {
        if failStarting, case .starting = entry { throw FixtureFailure.write }
        self.entry = entry
    }
}

private final class FixtureExecutor: Coordinator.Execution, @unchecked Sendable {
    var starts = 0
    var stops = 0
    var failStop = false
    var exit: Coordinator.Exit?

    func poll() -> Coordinator.Exit? { exit }
    func stop() throws {
        stops += 1
        if failStop {
            failStop = false
            throw FixtureFailure.stop
        }
    }
}

private actor FixtureTransport: Coordinator.Transport {
    struct Heartbeat {
        var leases: [String]
        var at: Double
        var admit: Bool
    }

    let lease: Worker.Lease
    var controller: Worker.Fence
    var heartbeats: [Heartbeat] = []
    var assignments = 0
    var reports: [Worker.Report] = []
    var receipts: [String] = []
    var nextStops: [String] = []
    var advanced = false
    var reportDropped = false
    var reportOutput = false
    var gate: PayloadGate?

    init(lease: Worker.Lease) {
        self.lease = lease
        controller = lease.controller
    }

    func sendStopsOnFinalHeartbeat(_ leases: [String]) { nextStops = leases }
    func advanceOnFinalHeartbeat() { advanced = true }
    func advanceFence() { controller = .init(controllerId: controller.controllerId, epoch: controller.epoch + 1) }
    func enableReportOutput() { reportOutput = true }
    func dropNextReport() { reportDropped = true }
    func suspendPayload(on gate: PayloadGate) { self.gate = gate }

    func register(capabilities: [Worker.Capability], sample: HostCapacitySample) -> Worker.Fence { controller }

    func heartbeat(leases: [String], admission: Worker.Admission, sample: HostCapacitySample) -> [String] {
        heartbeats.append(Heartbeat(leases: leases, at: sample.at, admit: admission.admit))
        guard heartbeats.count >= 2 else { return [] }
        if advanced { advanceFence() }
        return nextStops
    }

    func assignment() -> Worker.Lease {
        assignments += 1
        return lease
    }

    func payload(jobId: String, leaseId: String) async -> Worker.Payload {
        if let gate { await gate.suspend() }
        return .init(command: "fixture", cwd: "/fixture", timeoutMs: 100, reportOutput: reportOutput)
    }

    func report(_ report: Worker.Report) throws -> Worker.Fence {
        reports.append(report)
        if reportDropped {
            reportDropped = false
            throw Worker.Failure.transport
        }
        return controller
    }

    func stopReceipt(jobId: String, leaseId: String) throws -> Worker.Fence {
        receipts.append(leaseId)
        throw Worker.Failure.transport
    }
}

private actor PayloadGate {
    var requested = false
    var requestWaiter: CheckedContinuation<Void, Never>?
    var releaseWaiter: CheckedContinuation<Void, Never>?

    func suspend() async {
        requested = true
        requestWaiter?.resume()
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitForRequest() async {
        guard !requested else { return }
        await withCheckedContinuation { requestWaiter = $0 }
    }

    func release() {
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
