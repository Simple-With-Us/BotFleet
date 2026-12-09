import Testing
@testable import CompanionCore

@Suite("BusySendPolicy (BF-2444 Steer Default)")
struct BusySendPolicyTests {

    @Test("Unset or unrecognized workspace config defaults to steer")
    func defaultsToSteer() {
        #expect(BusySendPolicy.defaultMode == .steer)
        #expect(BusySendPolicy.resolveMode(configured: nil) == .steer)
        #expect(BusySendPolicy.resolveMode(configured: "") == .steer)
        #expect(BusySendPolicy.resolveMode(configured: "unknown") == .steer)
        #expect(BusySendPolicy.resolveMode(configured: "steer") == .steer)
    }

    @Test("Explicit queue configuration is preserved")
    func honorsExplicitQueue() {
        #expect(BusySendPolicy.resolveMode(configured: "queue") == .queue)
        #expect(BusySendPolicy.resolveMode(configured: "QUEUE") == .queue)
    }

    @Test("Busy active-thread send resolves to steer by default and allows per-send override")
    func resolvesActiveThreadDelivery() {
        #expect(
            BusySendPolicy.resolveDelivery(
                explicit: nil,
                configured: nil,
                isBusy: true,
                isViewingOtherThread: false
            ) == .steer
        )
        #expect(
            BusySendPolicy.resolveDelivery(
                explicit: .queue,
                configured: "steer",
                isBusy: true,
                isViewingOtherThread: false
            ) == .queue
        )
        #expect(
            BusySendPolicy.resolveDelivery(
                explicit: .steer,
                configured: "queue",
                isBusy: true,
                isViewingOtherThread: false
            ) == .steer
        )
        #expect(
            BusySendPolicy.resolveDelivery(
                explicit: nil,
                configured: nil,
                isBusy: false,
                isViewingOtherThread: false
            ) == nil
        )
        // Before workspace config loads, send no implicit override so an explicit
        // server-side "queue" setting is never clobbered.
        #expect(
            BusySendPolicy.resolveDelivery(
                explicit: nil,
                configured: nil,
                isBusy: true,
                isViewingOtherThread: false,
                configLoaded: false
            ) == nil
        )
        #expect(
            BusySendPolicy.resolveDelivery(
                explicit: .steer,
                configured: nil,
                isBusy: true,
                isViewingOtherThread: false,
                configLoaded: false
            ) == .steer
        )
    }

    @Test("Viewed non-active thread never steers or interrupts the active turn")
    func viewedThreadNeverSteersOrInterrupts() {
        #expect(
            BusySendPolicy.resolveDelivery(
                explicit: nil,
                configured: "steer",
                isBusy: true,
                isViewingOtherThread: true
            ) == nil
        )
        #expect(
            BusySendPolicy.shouldInterruptAfterQueuedSend(
                resolvedDelivery: .steer,
                serverQueued: true,
                isViewingOtherThread: true
            ) == false
        )
    }

    @Test("Interrupts after a queued response only when steer delivery fell back to the server queue")
    func interruptsOnlyWhenSteerFellBackToQueue() {
        #expect(
            BusySendPolicy.shouldInterruptAfterQueuedSend(
                resolvedDelivery: .steer,
                serverQueued: true,
                isViewingOtherThread: false
            ) == true
        )
        #expect(
            BusySendPolicy.shouldInterruptAfterQueuedSend(
                resolvedDelivery: .steer,
                serverQueued: false,
                isViewingOtherThread: false
            ) == false
        )
        #expect(
            BusySendPolicy.shouldInterruptAfterQueuedSend(
                resolvedDelivery: .queue,
                serverQueued: true,
                isViewingOtherThread: false
            ) == false
        )
    }
}
