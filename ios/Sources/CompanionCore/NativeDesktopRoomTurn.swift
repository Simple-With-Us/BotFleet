#if os(macOS)
/// A single native room round, including any speakers its replies invite.
public struct NativeDesktopRoomTurn: Sendable {
    public let frames: AsyncStream<Frame>
    private let task: Task<Void, Never>

    init(frames: AsyncStream<Frame>, task: Task<Void, Never>) {
        self.frames = frames
        self.task = task
    }

    /// Stop this round and wait for its provider and room admission to settle.
    /// The task belongs to this send, even after another send starts in the room.
    public func cancelAndDrain() async {
        task.cancel()
        await task.value
    }
}
#endif
