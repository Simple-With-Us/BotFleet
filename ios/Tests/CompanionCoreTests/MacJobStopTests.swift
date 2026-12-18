import Foundation
import Testing
@testable import CompanionCore

struct MacJobStopTests {
    private let generation = UUID()
    private let visit = UUID()

    @Test func selectionRequiresCurrentHostedJobIdentities() {
        let target = conversation()
        let first = job(1)
        #expect(MacJobStopSelection(conversation: target, visit: visit, jobs: [first]) != nil)
        #expect(MacJobStopSelection(conversation: target, visit: visit, jobs: []) == nil)
        #expect(MacJobStopSelection(conversation: target, visit: visit, jobs: [first, first]) == nil)
        #expect(MacJobStopSelection(conversation: conversation(host: .nativeThisMac), visit: visit, jobs: [first]) == nil)

        var invalid = job(2)
        invalid.id = "job_bad/path"
        #expect(MacJobStopSelection(conversation: target, visit: visit, jobs: [first, invalid]) == nil)
        for invalid in [job(2, bot: "other"), job(2, thread: "other"), job(2, status: .stopping), job(2, status: .completed)] {
            #expect(MacJobStopSelection(conversation: target, visit: visit, jobs: [first, invalid]) == nil)
        }
        for invalidStart in [0.0, -1.0, .nan, .infinity] {
            var invalid = job(2)
            invalid.startedAt = invalidStart
            #expect(MacJobStopSelection(conversation: target, visit: visit, jobs: [first, invalid]) == nil)
        }

        let room = conversation(.room("room"))
        #expect(MacJobStopSelection(conversation: room, visit: visit, jobs: [first, job(2, bot: "other", status: .queued)]) != nil)
        #expect(MacJobStopSelection(conversation: room, visit: visit, jobs: [first, job(2, thread: "other")]) == nil)
    }

    @Test func confirmationRejectsAReplacementAndAllowsAdditionalJobs() throws {
        let target = conversation()
        let first = job(1), second = job(2), extra = job(3)
        let selection = try #require(MacJobStopSelection(conversation: target, visit: visit, jobs: [first, second]))
        #expect(selection.isCurrent(conversation: target, visit: visit, jobs: [extra, second, first]))
        #expect(!selection.isCurrent(conversation: target, visit: UUID(), jobs: [first, second]))
        #expect(!selection.isCurrent(conversation: nil, visit: visit, jobs: [first, second]))
        #expect(!selection.isCurrent(conversation: conversation(generation: UUID()), visit: visit, jobs: [first, second]))
        #expect(!selection.isCurrent(conversation: target, visit: visit, jobs: [first, extra]))
        #expect(!selection.isCurrent(conversation: target, visit: visit, jobs: [first, second, second]))

        var replacement = second
        replacement.leaseId = "replacement-lease"
        #expect(!selection.isCurrent(conversation: target, visit: visit, jobs: [first, replacement]))
        var equivalent = second
        equivalent.leaseId = "caf\u{e9}"
        var otherLease = equivalent
        otherLease.leaseId = "cafe\u{301}"
        #expect(!selection.stillMatches(equivalent, in: [otherLease]))
        #expect(!selection.stillMatches(first, in: [first, first]))
        #expect(selection.stillMatches(second, in: [first, second, extra]))
        var changed = second
        changed.startedAt += 1
        #expect(!selection.isCurrent(conversation: target, visit: visit, jobs: [first, changed]))
    }

    @Test func aStatusChangeRetainsTheSameActiveJobOnlyOnTheOriginalLease() throws {
        let expected = job(1, status: .queued)
        let selection = try #require(MacJobStopSelection(conversation: conversation(), visit: visit, jobs: [expected]))
        var running = expected
        running.status = .running
        running.queuedReason = nil
        running.placedReason = "Capacity available"
        #expect(selection.isCurrent(conversation: conversation(), visit: visit, jobs: [running]))
        #expect(selection.stillMatches(expected, preflight: [running], live: [expected]))
        #expect(!selection.stillMatches(expected, preflight: [], live: [expected]))
        #expect(!selection.stillMatches(expected, preflight: [running], live: []))
        for status in [JobStatus.stopping, .killed, .completed, .failed, .lost, .unknown] {
            var ended = running
            ended.status = status
            #expect(!selection.stillMatches(expected, preflight: [ended], live: [running]))
            #expect(!selection.stillMatches(expected, preflight: [running], live: [ended]))
        }
        var changed = running
        changed.epoch = 2
        #expect(!selection.stillMatches(expected, preflight: [changed], live: [running]))
        changed = running
        changed.host = "new-host"
        #expect(!selection.stillMatches(expected, preflight: [running], live: [changed]))
        changed = running
        changed.endedAt = 1234
        #expect(!selection.stillMatches(expected, in: [changed]))
    }

    @Test @MainActor func submitsOnlyTheConfirmedJobsEvenWhenAnotherJobArrives() async throws {
        let target = conversation()
        let first = job(1), second = job(2), later = job(3)
        let selection = try #require(MacJobStopSelection(conversation: target, visit: visit, jobs: [first, second]))
        var live = [first, second]
        var sent: [JobSnapshot] = []

        let confirmed = await selection.submit(current: { true }, stillRunning: { live.contains($0) }) { snapshot in
            sent.append(snapshot)
            await Task.yield()
            live.removeAll { $0 == snapshot }
            if snapshot == first { live.append(later) }
        }

        #expect(confirmed == 2)
        #expect(sent == [first, second])
        #expect(live == [later])
    }

    @Test(arguments: [false, true]) @MainActor
    func stopsBeforeAMissingOrReplacedJob(replaceLease: Bool) async throws {
        let first = job(1), second = job(2), third = job(3)
        let selection = try #require(MacJobStopSelection(conversation: conversation(), visit: visit, jobs: [first, second, third]))
        var live = [first, second, third]
        var sent: [JobSnapshot] = []

        let confirmed = await selection.submit(current: { true }, stillRunning: { live.contains($0) }) { snapshot in
            sent.append(snapshot)
            await Task.yield()
            live.removeAll { $0 == second }
            if replaceLease {
                var replacement = second
                replacement.leaseId = "replacement-lease"
                live.append(replacement)
            }
        }

        #expect(confirmed == 1)
        #expect(sent == [first])
    }

    @Test @MainActor func stopsAfterTheFirstErrorAndCountsOnlyConfirmedRequests() async throws {
        struct Refused: Error {}
        let first = job(1), second = job(2), third = job(3)
        let selection = try #require(MacJobStopSelection(conversation: conversation(), visit: visit, jobs: [first, second, third]))
        var attempted: [JobSnapshot] = []

        let confirmed = await selection.submit(current: { true }, stillRunning: { _ in true }) { snapshot in
            attempted.append(snapshot)
            if snapshot == second { throw Refused() }
        }

        #expect(confirmed == 1)
        #expect(attempted == [first, second])
    }

    @Test @MainActor func stopsWhenTheVisitChangesDuringAConfirmedRequest() async throws {
        let first = job(1), second = job(2)
        let selection = try #require(MacJobStopSelection(conversation: conversation(), visit: visit, jobs: [first, second]))
        var currentVisit = visit
        var sent: [JobSnapshot] = []

        let confirmed = await selection.submit(current: { currentVisit == visit }, stillRunning: { _ in true }) { snapshot in
            sent.append(snapshot)
            await Task.yield()
            currentVisit = UUID()
        }

        #expect(confirmed == 1)
        #expect(sent == [first])
    }

    @Test @MainActor func cancellationPreventsTheNextStopRequest() async throws {
        let first = job(1), second = job(2)
        let selection = try #require(MacJobStopSelection(conversation: conversation(), visit: visit, jobs: [first, second]))
        let task = Task { @MainActor in
            var sent: [JobSnapshot] = []
            let confirmed = await selection.submit(current: { true }, stillRunning: { _ in true }) { snapshot in
                sent.append(snapshot)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return (confirmed, sent)
        }
        let (confirmed, sent) = await task.value
        #expect(confirmed == 1)
        #expect(sent == [first])
    }

    private func conversation(
        _ destination: MacComposerDestination = .bot("b1"),
        host: MacComposerHost = .thisMac(origin: HostRecord.thisMac.origin.url), generation: UUID? = nil
    ) -> MacComposerTarget {
        MacComposerTarget(generation: generation ?? self.generation, address: .init(
            host: host, destination: destination, threadId: "t1"
        ))
    }

    private func job(_ sequence: Int, bot: String = "b1", thread: String = "t1", status: JobStatus = .running) -> JobSnapshot {
        JobSnapshot(id: "job_01JABCDEFGHJKMNPQRSTVWXYZ\(sequence)", botId: bot, threadId: thread,
                    label: "pnpm test", status: status, startedAt: 1_000 + Double(sequence),
                    leaseId: "lease-\(sequence)", epoch: 1)
    }
}
