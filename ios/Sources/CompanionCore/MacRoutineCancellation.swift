#if os(macOS)
import Foundation

extension CompanionClient {
    /// The scoped endpoint refuses active work that changed while confirmation was open.
    public func cancelSelectedRoutineRun(_ run: RoutineRun) async throws -> RoutineRun {
        struct Snapshot: Encodable {
            let id, botId, routineId, runOn, status: String
            let createdAt, scheduledFor: Double
            let threadId: String?
            let startedAt: Double?
        }
        struct Body: Encodable { let expectedRun: Snapshot }
        struct Receipt: Decodable {
            let run: RoutineRun
            let interruption: String
        }
        guard BotOrganize.isMessageId(run.id), run.id.utf8.count <= 128 else { throw APIError.badURL }
        guard run.canCancel, run.coalescedInto == nil, !run.botId.isEmpty, !run.routineId.isEmpty,
              run.runOn == "bot" || run.runOn == "cloud",
              run.createdAt.isFinite, run.scheduledFor.isFinite,
              run.startedAt?.isFinite != false, run.threadId?.isEmpty != true,
              run.status == "queued" || (run.threadId != nil && run.startedAt != nil) else {
            throw APIError.transport("Refresh the run history before cancelling this run.")
        }
        let snapshot = Snapshot(
            id: run.id, botId: run.botId, routineId: run.routineId, runOn: run.runOn, status: run.status,
            createdAt: run.createdAt, scheduledFor: run.scheduledFor, threadId: run.threadId, startedAt: run.startedAt
        )
        let body = try JSONEncoder().encode(Body(expectedRun: snapshot))
        let data = try await computerRoute("POST", "/api/routine-runs/\(run.id)/cancel-selected", body: body,
                                           expectedDirectStatus: 200)
        guard let response = try? JSONDecoder().decode(Receipt.self, from: data),
              response.run.status == "cancelled", response.run.coalescedInto == nil,
              response.run.id.utf8.elementsEqual(run.id.utf8),
              response.run.botId.utf8.elementsEqual(run.botId.utf8),
              response.run.routineId.utf8.elementsEqual(run.routineId.utf8),
              response.run.runOn == run.runOn, response.run.createdAt == run.createdAt,
              response.run.scheduledFor == run.scheduledFor, response.run.startedAt == run.startedAt,
              response.run.threadId.map({ Array($0.utf8) }) == run.threadId.map({ Array($0.utf8) }),
              let finishedAt = response.run.finishedAt, finishedAt.isFinite, finishedAt > 0 else {
            throw APIError.transport("The host couldn’t confirm the cancellation.\u{00A0} Refresh the run history.")
        }
        let validInterruption = run.status == "queued"
            ? response.interruption == "not-needed"
            : response.interruption == "requested" || response.interruption == "prevented"
                || response.interruption == "unconfirmed"
        guard validInterruption else {
            throw APIError.transport("The host couldn’t confirm the cancellation.\u{00A0} Refresh the run history.")
        }
        if run.status != "queued", response.interruption == "unconfirmed" {
            throw APIError.transport("The scheduler cancelled the run, but its conversation may still be running.\u{00A0} Check the conversation.")
        }
        return response.run
    }
}
#endif
