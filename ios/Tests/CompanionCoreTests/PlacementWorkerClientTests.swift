import XCTest
@testable import CompanionCore

@MainActor
final class PlacementWorkerClientTests: XCTestCase {
    private typealias Worker = PlacementWorkerClient

    private let controllerId = "server:11111111-1111-4111-8111-111111111111"
    private let workerId = "mac:22222222-2222-4222-8222-222222222222"
    private let sample = HostCapacitySample(at: 1, cores: 8, storage: HostStorageState(online: true))

    func testRegisterSendsStrictEnvelopeAndExplicitUnknownCapacity() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlacementWorkerFixtureProtocol.self]
        let credentialId = UUID().uuidString.lowercased()
        let secret = fixtureSecret()
        let client = try makeWorker(
            credentialId: credentialId,
            secret: secret,
            configuration: configuration
        )
        let controllerId = controllerId
        let workerId = workerId
        PlacementWorkerFixtureProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://worker.fixture.test/api/placement/worker/register")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json; charset=utf-8")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization") ==
                "BotFleet-Worker bfw1.\(credentialId).\(secret.exposeSecret())")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "x-botfleet-gate-token"))

            let body = try PlacementWorkerFixtureProtocol.body(request)
            XCTAssertEqual(Set(body.keys), [
                "authVersion", "hostId", "audience", "role", "controllerId", "epoch", "version", "capabilities", "sample",
            ])
            XCTAssertEqual(body["authVersion"] as? String, "1")
            XCTAssertEqual(body["hostId"] as? String, workerId)
            XCTAssertEqual(body["audience"] as? String, controllerId)
            XCTAssertEqual(body["role"] as? String, "execution-worker")
            XCTAssertEqual(body["controllerId"] as? String, controllerId)
            XCTAssertEqual(body["epoch"] as? Int, 0)
            XCTAssertEqual(body["version"] as? String, PlacementWireVersion.current)
            XCTAssertEqual(body["capabilities"] as? [String], ["shell", "macos"])

            let sample = try XCTUnwrap(body["sample"] as? [String: Any])
            XCTAssertEqual(sample["at"] as? Double, 1)
            XCTAssertEqual(sample["cores"] as? Double, 8)
            for unknownField in [
                "loadPerCore", "ramTotalBytes", "ramAvailableBytes", "memoryPressure",
                "memoryAvailablePercent", "swapTotalBytes", "swapUsedBytes", "diskTotalBytes",
                "diskFreeBytes", "inodesTotal", "inodesFree", "dataVolume", "rootDiskFreeBytes",
            ] {
                XCTAssertTrue(sample[unknownField] is NSNull, unknownField)
            }
            let storage = try XCTUnwrap(sample["storage"] as? [String: Any])
            XCTAssertEqual(storage["online"] as? Bool, true)
            XCTAssertTrue(storage["dataDevice"] is NSNull)
            XCTAssertTrue(storage["rootDevice"] is NSNull)
            return (200, ["controllerId": controllerId, "epoch": 0, "accepted": true])
        }
        defer { PlacementWorkerFixtureProtocol.handler = nil }
        let fence = try await client.register(capabilities: [.shell, .macos], sample: sample)
        XCTAssertEqual(fence, Worker.Fence(controllerId: controllerId, epoch: 0))
    }

    func testHeartbeatSequenceBelongsToTheAcknowledgedRegistration() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        defer { PlacementWorkerFixtureProtocol.handler = nil }
        for id in [UUID().uuidString.lowercased(), UUID().uuidString.lowercased(), nil] {
            PlacementWorkerFixtureProtocol.handler = { _ in
                var response: [String: Any] = ["controllerId": controllerId, "epoch": 0, "accepted": true]
                if let id { response["registrationId"] = id }
                return (200, response)
            }
            _ = try await client.register(capabilities: [.macos], sample: sample)
            for sequence in 1...3 {
                PlacementWorkerFixtureProtocol.handler = { request in
                    let body = try PlacementWorkerFixtureProtocol.body(request)
                    if let id {
                        let order = try XCTUnwrap(body["order"] as? [String: Any])
                        XCTAssertEqual(order["registrationId"] as? String, id)
                        XCTAssertEqual(order["sequence"] as? Int, sequence)
                    } else {
                        XCTAssertNil(body["order"])
                    }
                    if sequence == 2 { throw URLError(.timedOut) }
                    return (200, ["controllerId": controllerId, "epoch": 0, "pendingStops": ["lease"]])
                }
                if sequence == 2 {
                    await expectFailure(.transport) {
                        try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
                    }
                } else {
                    let stops = try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
                    XCTAssertEqual(stops, ["lease"])
                }
            }
        }
    }

    func testMalformedReceiptCannotEnableAnUnorderedRegistration() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        defer { PlacementWorkerFixtureProtocol.handler = nil }
        for invalid in ["bad id", "", NSNull(), 42] as [Any] {
            PlacementWorkerFixtureProtocol.handler = { _ in
                (200, ["controllerId": controllerId, "epoch": 0, "accepted": true, "registrationId": invalid])
            }
            await expectFailure(.invalidResponse) {
                try await client.register(capabilities: [.macos], sample: sample)
            }
            await expectFailure(.invalidRequest) {
                try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
            }
        }
    }

    func testLostReplacementReceiptBlocksHeartbeatUntilReregistered() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        defer { PlacementWorkerFixtureProtocol.handler = nil }
        let first = UUID().uuidString.lowercased()
        PlacementWorkerFixtureProtocol.handler = { _ in
            (200, ["controllerId": controllerId, "epoch": 0, "accepted": true, "registrationId": first])
        }
        _ = try await client.register(capabilities: [.macos], sample: sample)
        PlacementWorkerFixtureProtocol.handler = { _ in throw URLError(.timedOut) }
        await expectFailure(.transport) {
            try await client.register(capabilities: [.macos], sample: sample)
        }
        PlacementWorkerFixtureProtocol.handler = { _ in
            XCTFail("An uncertain registration cannot send an ordered or legacy heartbeat")
            throw URLError(.badServerResponse)
        }
        await expectFailure(.invalidRequest) {
            try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
        }

        let replacement = UUID().uuidString.lowercased()
        PlacementWorkerFixtureProtocol.handler = { _ in
            (200, ["controllerId": controllerId, "epoch": 0, "accepted": true, "registrationId": replacement])
        }
        _ = try await client.register(capabilities: [.macos], sample: sample)
        PlacementWorkerFixtureProtocol.handler = { request in
            let body = try PlacementWorkerFixtureProtocol.body(request)
            let order = try XCTUnwrap(body["order"] as? [String: Any])
            XCTAssertEqual(order["registrationId"] as? String, replacement)
            XCTAssertEqual(order["sequence"] as? Int, 1)
            return (200, ["controllerId": controllerId, "epoch": 0, "pendingStops": []])
        }
        let stops = try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
        XCTAssertTrue(stops.isEmpty)
    }

    func testNewEpochDiscardsTheOldRegistration() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        let id = UUID().uuidString.lowercased()
        defer { PlacementWorkerFixtureProtocol.handler = nil }
        PlacementWorkerFixtureProtocol.handler = { _ in
            (200, ["controllerId": controllerId, "epoch": 0, "accepted": true, "registrationId": id])
        }
        _ = try await client.register(capabilities: [.macos], sample: sample)
        PlacementWorkerFixtureProtocol.handler = { request in
            let body = try PlacementWorkerFixtureProtocol.body(request)
            XCTAssertNotNil(body["order"])
            return (409, ["controllerId": controllerId, "epoch": 1, "error": "new controller"])
        }
        await expectFailure(.refused(status: 409)) {
            try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
        }
        PlacementWorkerFixtureProtocol.handler = { request in
            let body = try PlacementWorkerFixtureProtocol.body(request)
            XCTAssertEqual(body["epoch"] as? Int, 1)
            XCTAssertNil(body["order"])
            return (409, ["controllerId": controllerId, "epoch": 1, "error": "register again"])
        }
        await expectFailure(.refused(status: 409)) {
            try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
        }
    }

    func testConflictAdoptsOnlyNewerFenceForTheEnrolledController() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        let differentController = "server:33333333-3333-4333-8333-333333333333"
        defer { PlacementWorkerFixtureProtocol.handler = nil }

        PlacementWorkerFixtureProtocol.handler = { _ in
            (409, ["controllerId": controllerId, "epoch": 2, "error": "stale fence"])
        }
        await expectFailure(.refused(status: 409)) {
            try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
        }
        var fence = await client.controller
        XCTAssertEqual(fence, Worker.Fence(controllerId: controllerId, epoch: 2))

        PlacementWorkerFixtureProtocol.handler = { request in
            let body = try PlacementWorkerFixtureProtocol.body(request)
            XCTAssertEqual(body["epoch"] as? Int, 2)
            return (409, ["controllerId": differentController, "epoch": 3, "error": "different controller"])
        }
        await expectFailure(.refused(status: 409)) { try await client.assignment() }
        fence = await client.controller
        XCTAssertEqual(fence, Worker.Fence(controllerId: controllerId, epoch: 2))
    }

    func testAssignmentRejectsLeaseForAnotherWorkerAndDoesNotChangeFence() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        defer { PlacementWorkerFixtureProtocol.handler = nil }
        PlacementWorkerFixtureProtocol.handler = { _ in
            (200, [
                "controllerId": controllerId, "epoch": 0, "accepted": true,
                "lease": [
                    "controllerId": controllerId, "epoch": 0, "leaseId": "lease-1", "jobId": "job-1",
                    "host": "mac:33333333-3333-4333-8333-333333333333",
                ],
            ])
        }
        await expectFailure(.invalidResponse) { try await client.assignment() }
        let fence = await client.controller
        XCTAssertEqual(fence, Worker.Fence(controllerId: controllerId, epoch: 0))
    }

    func testOnlyReportMayAcceptNewerSuccessfulFence() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        defer { PlacementWorkerFixtureProtocol.handler = nil }
        PlacementWorkerFixtureProtocol.handler = { _ in
            (200, ["controllerId": controllerId, "epoch": 2, "accepted": true])
        }
        await expectFailure(.staleFence) {
            try await client.register(capabilities: [.macos], sample: sample)
        }
        let unchanged = await client.controller
        XCTAssertEqual(unchanged.epoch, 0)

        let reply = try await client.report(.init(
            jobId: "job-1", leaseId: "lease-1", status: .lost, endedAt: 2
        ))
        XCTAssertEqual(reply.epoch, 2)
        let adopted = await client.controller
        XCTAssertEqual(adopted, reply)
    }

    func testPayloadOutputCapabilityIsOptIn() async throws {
        let client = try mockedWorker()
        let controllerId = controllerId
        defer { PlacementWorkerFixtureProtocol.handler = nil }

        for capability in [nil, false, true] as [Bool?] {
            PlacementWorkerFixtureProtocol.handler = { _ in
                var payload: [String: Any] = [
                    "controllerId": controllerId, "epoch": 0, "accepted": true,
                    "command": "fixture", "cwd": "/fixture", "timeoutMs": 100,
                ]
                if let capability { payload["reportOutput"] = capability }
                return (200, payload)
            }
            let payload = try await client.payload(jobId: "job-1", leaseId: "lease-1")
            XCTAssertEqual(payload.reportOutput, capability == true)
        }
        PlacementWorkerFixtureProtocol.handler = { _ in
            (200, ["controllerId": controllerId, "epoch": 0, "accepted": false, "reportOutput": true])
        }
        await expectFailure(.invalidResponse) {
            try await client.payload(jobId: "job-1", leaseId: "lease-1")
        }
    }

    func testOutputCaptureTruncatesAtACompleteLine() {
        let cap = Worker.CommandOutput.maxUTF8Bytes
        let firstLine = "fixture stdout\n"
        let bytes = Data((firstLine + String(repeating: "é", count: cap)).utf8.prefix(cap + 1))
        let output = Worker.CommandOutput.capture(bytes)
        XCTAssertEqual(output.text, firstLine)
        XCTAssertTrue(output.truncated)
        XCTAssertEqual(Worker.CommandOutput.capture(Data("portable output".utf8)),
                       .init(text: "portable output", truncated: false))
    }

    func testRejectsCleartextOffLoopback() {
        XCTAssertThrowsError(try makeWorker(origin: "http://worker.fixture.test:7800")) { error in
            XCTAssertEqual(error as? SavedHostError, .invalidOrigin)
        }
    }

    // The Node contract fixture alone supplies these ephemeral loopback settings.
    func testControllerLoopback() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let origin = environment["BOTFLEET_SWIFT_WORKER_FIXTURE_ORIGIN"] else {
            throw XCTSkip("Start the Node placement worker contract fixture to exercise real HTTP")
        }
        let redirectOrigin = try XCTUnwrap(environment["BOTFLEET_SWIFT_WORKER_FIXTURE_REDIRECT_ORIGIN"])
        try requireFixtureOrigin(origin)
        try requireFixtureOrigin(redirectOrigin)
        let credentialId = try XCTUnwrap(environment["BOTFLEET_SWIFT_WORKER_FIXTURE_CREDENTIAL"])
        let secret = try RedactedSecret(XCTUnwrap(environment["BOTFLEET_SWIFT_WORKER_FIXTURE_SECRET"]))
        let client = try makeWorker(origin: origin, credentialId: credentialId, secret: secret)

        let registered = try await client.register(capabilities: [.shell, .macos], sample: sample)
        XCTAssertEqual(registered, Worker.Fence(controllerId: controllerId, epoch: 0))
        let initialStops = try await client.heartbeat(leases: [], admission: .init(admit: true), sample: sample)
        XCTAssertTrue(initialStops.isEmpty)
        let lease = try await client.assignment()
        XCTAssertEqual(lease.jobId, "swift-fixture-job")
        XCTAssertEqual(lease.host, workerId)
        let payload = try await client.payload(jobId: lease.jobId, leaseId: lease.leaseId)
        XCTAssertEqual(payload.command, "xcodebuild -version")
        XCTAssertEqual(payload.cwd, "/fixture")
        XCTAssertEqual(payload.timeoutMs, 60_000)
        var nextSample = sample
        nextSample.at += 1
        let pendingStops = try await client.heartbeat(leases: [lease.leaseId], admission: .init(admit: true), sample: nextSample)
        XCTAssertEqual(pendingStops, [lease.leaseId])
        _ = try await client.stopReceipt(jobId: lease.jobId, leaseId: lease.leaseId)
        let report = Worker.Report(
            jobId: lease.jobId, leaseId: lease.leaseId, status: .killed, endedAt: 2_000
        )
        _ = try await client.report(report)
        _ = try await client.report(report)

        let redirected = try makeWorker(origin: redirectOrigin, credentialId: credentialId, secret: secret)
        await expectFailure(.refused(status: 307)) {
            try await redirected.register(capabilities: [.macos], sample: sample)
        }
    }

    #if os(macOS)
    // Run only against a fresh, independent controller with one fixture job.
    func testNativeCoordinatorRunsFixedMacJobOnLoopback() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["BOTFLEET_SWIFT_WORKER_RUN_XCODE_FIXTURE"] == "1",
              let origin = environment["BOTFLEET_SWIFT_WORKER_FIXTURE_ORIGIN"] else {
            throw XCTSkip("Start the isolated Mac job fixture to exercise the real coordinator")
        }
        try requireFixtureOrigin(origin)
        let credentialId = try XCTUnwrap(environment["BOTFLEET_SWIFT_WORKER_FIXTURE_CREDENTIAL"])
        let secret = try RedactedSecret(XCTUnwrap(environment["BOTFLEET_SWIFT_WORKER_FIXTURE_SECRET"]))
        let client = try makeWorker(origin: origin, credentialId: credentialId, secret: secret)
        let jobId = try XCTUnwrap(environment["BOTFLEET_SWIFT_WORKER_FIXTURE_JOB_ID"])
        let cwd = try XCTUnwrap(environment["BOTFLEET_SWIFT_WORKER_FIXTURE_CWD"])
        let kind = try XCTUnwrap(MacFixtureWork(rawValue: environment["BOTFLEET_SWIFT_WORKER_FIXTURE_WORK_KIND"] ?? ""))
        guard !jobId.isEmpty, cwd.hasPrefix("/") else { throw Worker.Failure.invalidConfiguration }
        let workerDirectory = URL(fileURLWithPath: cwd, isDirectory: true)
        let expectedHost = workerId
        let expectedFence = Worker.Fence(controllerId: controllerId, epoch: 0)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bf-mac-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try PlacementWorkerFileJournal(directory: directory, workerHostId: workerId)
        let output = directory.appendingPathComponent("fixture-output.log")
        let sample = sample
        let coordinator = PlacementWorkerCoordinator(
            transport: client, journal: journal,
            observe: { .init(sample: sample, admission: .init(admit: true)) },
            now: { Date().timeIntervalSince1970 * 1_000 },
            start: { lease, payload in
                guard lease.jobId == jobId, lease.host == expectedHost, lease.controller == expectedFence,
                      !lease.leaseId.isEmpty, payload.command == kind.command, payload.cwd == cwd,
                      payload.timeoutMs == 60_000, payload.reportOutput,
                      try workerDirectory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                    throw Worker.Failure.invalidConfiguration
                }
                return try MacFixtureExecution(kind: kind, cwd: workerDirectory, privateDirectory: directory, output: output)
            }
        )
        try await coordinator.tick()
        guard case .starting = try journal.load() else {
            return XCTFail("Fixture did not start its one Mac job")
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(25)
        while clock.now < deadline {
            try await coordinator.tick()
            if try journal.load() == nil {
                let bytes = try MacFixtureExecution.readOutputPrefix(output)
                XCTAssertLessThanOrEqual(bytes.count, Worker.CommandOutput.maxUTF8Bytes)
                let result = try XCTUnwrap(String(data: bytes, encoding: .utf8))
                switch kind {
                case .xcode:
                    let lines = result.split(whereSeparator: \.isNewline)
                    XCTAssertEqual(lines.count, 2)
                    XCTAssertTrue(lines.first?.hasPrefix("Xcode ") == true)
                    XCTAssertTrue(lines.last?.hasPrefix("Build version ") == true)
                case .portable:
                    XCTAssertEqual(result, "placement-overflow\nplacement-stderr\n")
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        try? await coordinator.revoke()
        XCTFail("The loopback controller did not settle the Mac fixture job")
    }
    #endif

    private func makeWorker(
        origin: String = "https://worker.fixture.test",
        credentialId: String = UUID().uuidString.lowercased(),
        secret: RedactedSecret? = nil,
        configuration: URLSessionConfiguration = .ephemeral
    ) throws -> Worker {
        try Worker(
            origin: HostOrigin(origin), credentialId: credentialId, secret: secret ?? fixtureSecret(),
            workerHostId: workerId, audience: controllerId,
            controller: .init(controllerId: controllerId, epoch: 0), configuration: configuration
        )
    }

    private func mockedWorker() throws -> Worker {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PlacementWorkerFixtureProtocol.self]
        return try makeWorker(configuration: configuration)
    }

    private func fixtureSecret() -> RedactedSecret {
        let randomHex = (UUID().uuidString + UUID().uuidString).lowercased().replacingOccurrences(of: "-", with: "")
        return RedactedSecret(randomHex)
    }

    private func requireFixtureOrigin(_ origin: String) throws {
        guard let components = URLComponents(string: origin),
              components.scheme == "http", components.host == "127.0.0.1",
              let port = components.port, port > 1024, port != 8799, port != 8800,
              components.user == nil, components.password == nil,
              components.path.isEmpty, components.query == nil, components.fragment == nil else {
            throw Worker.Failure.invalidConfiguration
        }
    }

    private func expectFailure<Value>(
        _ expected: Worker.Failure,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Value
    ) async {
        do {
            _ = try await operation()
            XCTFail("Expected worker request to fail", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? Worker.Failure, expected, file: file, line: line)
        }
    }
}

#if os(macOS)
private enum MacFixtureWork: String {
    case xcode
    case portable

    var command: String {
        switch self {
        case .xcode: "xcodebuild -version"
        case .portable: #"printf '%s\n' placement-overflow && printf '%s\n' placement-stderr >&2"#
        }
    }
}

private final class MacFixtureExecution: PlacementWorkerCoordinator.Execution, @unchecked Sendable {
    private let process = Process()
    private let output: URL

    init(kind: MacFixtureWork, cwd: URL, privateDirectory: URL, output: URL) throws {
        self.output = output
        // An existing output file detects any second launch in this fixture.
        try Data().write(to: output, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: output)
        defer { try? handle.close() }
        switch kind {
        case .xcode:
            process.executableURL = URL(fileURLWithPath: "/usr/bin/xcodebuild")
            process.arguments = ["-version"]
        case .portable:
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", kind.command]
        }
        process.currentDirectoryURL = cwd
        process.environment = [
            "PATH": "/usr/bin:/bin",
            "HOME": privateDirectory.path,
            "TMPDIR": privateDirectory.path,
            "CFFIXED_USER_HOME": privateDirectory.path,
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
    }

    func poll() -> PlacementWorkerCoordinator.Exit? {
        guard !process.isRunning else { return nil }
        let code = Int(process.terminationStatus)
        return .init(status: code == 0 ? .completed : .failed, exitCode: code, output: capturedOutput())
    }

    private func capturedOutput() -> PlacementWorkerClient.CommandOutput? {
        guard let bytes = try? Self.readOutputPrefix(output) else { return nil }
        return PlacementWorkerClient.CommandOutput.capture(bytes)
    }

    static func readOutputPrefix(_ file: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        return try handle.read(upToCount: PlacementWorkerClient.CommandOutput.maxUTF8Bytes + 1) ?? Data()
    }

    func stop() {
        if process.isRunning { process.terminate() }
    }

    deinit { stop() }
}
#endif

private final class PlacementWorkerFixtureProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, [String: Any]))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        do {
            let handler = try XCTUnwrap(Self.handler)
            let (status, payload) = try handler(request)
            let response = try XCTUnwrap(HTTPURLResponse(
                url: XCTUnwrap(request.url), statusCode: status, httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            ))
            let body = try JSONSerialization.data(withJSONObject: payload)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func body(_ request: URLRequest) throws -> [String: Any] {
        let data: Data
        if let body = request.httpBody {
            data = body
        } else {
            let stream = try XCTUnwrap(request.httpBodyStream)
            stream.open()
            defer { stream.close() }
            var streamed = Data()
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                streamed.append(contentsOf: buffer.prefix(count))
            }
            data = streamed
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
