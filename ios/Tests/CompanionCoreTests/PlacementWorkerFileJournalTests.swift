import Darwin
import XCTest
@testable import CompanionCore

final class PlacementWorkerFileJournalTests: XCTestCase {
    private typealias Journal = PlacementWorkerFileJournal
    private typealias Worker = PlacementWorkerClient
    private let workerId = "mac:22222222-2222-4222-8222-222222222222"
    private let otherWorkerId = "mac:33333333-3333-4333-8333-333333333333"

    func testStartingAndExactTerminalReportSurviveReopen() throws {
        let directory = try makeDirectory()
        let lease = try makeLease()
        let report = Worker.Report(
            jobId: lease.jobId, leaseId: lease.leaseId, status: .failed, exitCode: 143,
            signal: "SIGTERM", endedAt: 9_876.125, reason: "fixture exit"
        )
        do {
            let journal = try Journal(directory: directory, workerHostId: workerId)
            XCTAssertNil(try journal.load())
            try journal.replace(with: .starting(lease))
        }
        do {
            let journal = try Journal(directory: directory, workerHostId: workerId)
            guard case .starting(let reopened) = try journal.load() else { return XCTFail("Missing starting lease") }
            XCTAssertEqual(reopened, lease)
            try journal.replace(with: .terminal(lease, report))
        }
        do {
            let journal = try Journal(directory: directory, workerHostId: workerId)
            guard case .terminal(let reopened, let replay) = try journal.load() else { return XCTFail("Missing terminal report") }
            XCTAssertEqual(reopened, lease)
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            XCTAssertEqual(try encoder.encode(report), try encoder.encode(replay))
            try journal.replace(with: nil)
        }
        let journal = try Journal(directory: directory, workerHostId: workerId)
        XCTAssertNil(try journal.load())
        for name in ["worker.lock", "worker.json"] {
            let attrs = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(name).path)
            XCTAssertEqual(attrs[.posixPermissions] as? NSNumber, 0o600)
        }
    }

    func testMaximumEscapedOutputSurvivesReopenAndMetadataKeepsItsOwnLimit() throws {
        let directory = try makeDirectory()
        let lease = try makeLease()
        let cap = Worker.CommandOutput.maxUTF8Bytes
        let output = Worker.CommandOutput(text: String(repeating: "\u{0000}", count: cap), truncated: true)
        let report = Worker.Report(jobId: lease.jobId, leaseId: lease.leaseId, status: .completed, endedAt: 10, output: output)
        do {
            let journal = try Journal(directory: directory, workerHostId: workerId)
            try journal.replace(with: .terminal(lease, report))

            var oversized = report
            oversized.output?.text.append("x")
            XCTAssertThrowsError(try journal.replace(with: .terminal(lease, oversized)))
            oversized = report
            oversized.reason = String(repeating: "x", count: 16 * 1024)
            XCTAssertThrowsError(try journal.replace(with: .terminal(lease, oversized)))
        }
        let journal = try Journal(directory: directory, workerHostId: workerId)
        guard case .terminal(let reopened, let replay) = try journal.load() else {
            return XCTFail("Missing terminal report")
        }
        XCTAssertEqual(reopened, lease)
        XCTAssertEqual(replay.output, output)
        try journal.replace(with: nil)
        XCTAssertNil(try journal.load())
    }

    func testReadsValidMetadataWithAlternateJSONFormatting() throws {
        let directory = try makeDirectory()
        let state = directory.appendingPathComponent("worker.json")
        let lease = try makeLease()
        let journal = try Journal(directory: directory, workerHostId: workerId)
        try journal.replace(with: .held(lease))
        let valid = try JSONSerialization.jsonObject(with: Data(contentsOf: state))
        try JSONSerialization.data(withJSONObject: valid, options: [.prettyPrinted, .withoutEscapingSlashes]).write(to: state)
        guard case .held(let held) = try journal.load() else { return XCTFail("Missing reformatted lease") }
        XCTAssertEqual(held, lease)
        try journal.replace(with: nil)
        XCTAssertNil(try journal.load())
    }

    func testRefusesSecondOwnerAndKeepsLockInodeOnReopen() throws {
        let directory = try makeDirectory()
        let lock = directory.appendingPathComponent("worker.lock")
        var journal: Journal? = try Journal(directory: directory, workerHostId: workerId)
        let before = try FileManager.default.attributesOfItem(atPath: lock.path)[.systemFileNumber] as? NSNumber
        XCTAssertNotNil(before)
        XCTAssertThrowsError(try Journal(directory: directory, workerHostId: workerId)) { error in
            XCTAssertEqual(error as? Journal.Failure, .alreadyOwned)
        }
        XCTAssertNil(try journal?.load())
        journal = nil
        let reopened = try Journal(directory: directory, workerHostId: workerId)
        XCTAssertNil(try reopened.load())
        let after = try FileManager.default.attributesOfItem(atPath: lock.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(before, after)
    }

    func testMalformedOversizedAndForeignStateCannotBeOverwritten() throws {
        let directory = try makeDirectory()
        let state = directory.appendingPathComponent("worker.json")
        let journal = try Journal(directory: directory, workerHostId: workerId)
        let valid = try Data(contentsOf: state)
        for bytes in [
            Data("{".utf8),
            Data(repeating: 0x20, count: 16 * 1024 + 1),
            Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: workerId, with: otherWorkerId).utf8),
            Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: "{", with: "{\"payload\":\"fixture\",").utf8),
        ] {
            try bytes.write(to: state)
            XCTAssertThrowsError(try journal.load())
            XCTAssertThrowsError(try journal.replace(with: nil))
            XCTAssertEqual(try Data(contentsOf: state), bytes)
        }
    }

    func testMismatchedReportAndWorkerLeaveValidStateIntact() throws {
        let directory = try makeDirectory()
        let lease = try makeLease()
        let path = directory.appendingPathComponent("worker.json")
        do {
            let journal = try Journal(directory: directory, workerHostId: workerId)
            try journal.replace(with: .held(lease))
            let valid = try Data(contentsOf: path)
            let badReport = Worker.Report(jobId: lease.jobId, leaseId: "another", status: .lost, endedAt: 1)
            XCTAssertThrowsError(try journal.replace(with: .terminal(lease, badReport)))
            XCTAssertThrowsError(try journal.replace(with: .starting(makeLease(host: otherWorkerId))))
            XCTAssertEqual(try Data(contentsOf: path), valid)
        }
        XCTAssertThrowsError(try Journal(directory: directory, workerHostId: otherWorkerId)) { error in
            XCTAssertEqual(error as? Journal.Failure, .invalidState)
        }
        let reopened = try Journal(directory: directory, workerHostId: workerId)
        guard case .held(let held) = try reopened.load() else { return XCTFail("Missing held lease") }
        XCTAssertEqual(held, lease)
    }

    func testLooseHardLinkedAndSymlinkedFilesArePreserved() throws {
        let directory = try makeDirectory()
        let journal = try Journal(directory: directory, workerHostId: workerId)
        let state = directory.appendingPathComponent("worker.json")
        let extra = directory.appendingPathComponent("extra")
        let original = try Data(contentsOf: state)

        XCTAssertEqual(chmod(state.path, 0o644), 0)
        XCTAssertThrowsError(try journal.replace(with: nil))
        XCTAssertEqual(try Data(contentsOf: state), original)
        XCTAssertEqual(chmod(state.path, 0o600), 0)

        XCTAssertEqual(link(state.path, extra.path), 0)
        XCTAssertThrowsError(try journal.replace(with: nil))
        XCTAssertEqual(try Data(contentsOf: extra), original)
        XCTAssertEqual(unlink(state.path), 0)
        XCTAssertEqual(symlink(extra.path, state.path), 0)
        XCTAssertThrowsError(try journal.replace(with: nil))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: state.path), extra.path)
        XCTAssertEqual(try Data(contentsOf: extra), original)
    }

    func testMissingStateOrReplacedLockCannotCreateAnEmptyJournal() throws {
        let first = try makeDirectory()
        do {
            let journal = try Journal(directory: first, workerHostId: workerId)
            try journal.replace(with: .starting(makeLease()))
        }
        let state = first.appendingPathComponent("worker.json")
        XCTAssertEqual(unlink(state.path), 0)
        XCTAssertThrowsError(try Journal(directory: first, workerHostId: workerId))
        XCTAssertFalse(FileManager.default.fileExists(atPath: state.path))

        let second = try makeDirectory()
        let journal = try Journal(directory: second, workerHostId: workerId)
        let lock = second.appendingPathComponent("worker.lock")
        let savedState = second.appendingPathComponent("worker.json")
        let before = try Data(contentsOf: savedState)
        XCTAssertEqual(unlink(lock.path), 0)
        XCTAssertThrowsError(try Journal(directory: second, workerHostId: workerId))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lock.path))
        XCTAssertThrowsError(try journal.replace(with: nil))
        XCTAssertEqual(try Data(contentsOf: savedState), before)
    }

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeLease(host: String? = nil) throws -> Worker.Lease {
        try JSONDecoder().decode(Worker.Lease.self, from: Data("""
            {"controllerId":"server:11111111-1111-4111-8111-111111111111",
             "epoch":1,"jobId":"job-1","leaseId":"lease-1","host":"\(host ?? workerId)"}
            """.utf8))
    }
}
