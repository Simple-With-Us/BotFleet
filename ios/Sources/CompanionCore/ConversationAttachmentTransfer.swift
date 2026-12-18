import Combine
import Foundation

public typealias ConversationAttachmentProgressHandler = @MainActor @Sendable (_ received: Int, _ total: Int) -> Void

/// One Save File operation, bound to the visible message and its current host.
/// The FileDocument can only be created from the revalidated completion.
@MainActor
final class ConversationAttachmentTransfer: ObservableObject {
    enum Phase: Equatable {
        case idle
        case preparing
        case receiving(Int, Int)
    }

    @Published private(set) var phase: Phase = .idle
    private var activeID: UUID?
    private var task: Task<Void, Never>?

    deinit { task?.cancel() }

    @discardableResult
    func start(
        isCurrent: @escaping @MainActor () -> Bool,
        load: @escaping @MainActor (ConversationAttachmentProgressHandler?) async throws -> Data,
        completion: @escaping @MainActor (Result<Data, Error>) -> Void
    ) -> Task<Void, Never>? {
        guard activeID == nil, isCurrent() else { return nil }
        let id = UUID()
        activeID = id
        phase = .preparing
        let request = Task { @MainActor [weak self] in
            guard self?.activeID == id else { return }
            defer { if self?.activeID == id { self?.reset() } }
            guard !Task.isCancelled, isCurrent() else { return }
            let result: Result<Data, Error>
            do {
                let data = try await load { [weak self] received, total in
                    guard let self, self.activeID == id, !Task.isCancelled else { return }
                    self.receive(received, of: total)
                }
                result = .success(data)
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch {
                result = .failure(error)
            }
            guard self?.activeID == id, !Task.isCancelled, isCurrent() else { return }
            completion(result)
        }
        task = request
        return request
    }

    func cancel() {
        let previous = task
        reset()
        previous?.cancel()
    }

    private func reset() {
        activeID = nil
        task = nil
        phase = .idle
    }

    private func receive(_ received: Int, of total: Int) {
        guard total > 0, total <= ChatAttachments.fileMaxBytes, received >= 0, received <= total else { return }
        if case .receiving(let previous, let expected) = phase {
            guard total == expected, received > previous else { return }
        }
        phase = .receiving(received, total)
    }
}
