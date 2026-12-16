import XCTest
@testable import CompanionCore

private actor SuspendedHostLoad {
    private var continuation: CheckedContinuation<[HostRecord]?, Never>?
    func load() async -> [HostRecord]? { await withCheckedContinuation { continuation = $0 } }
    func started() -> Bool { continuation != nil }
    func finish(_ hosts: [HostRecord]?) { continuation?.resume(returning: hosts); continuation = nil }
}

@MainActor
final class MacLocalConnectionBootstrapTests: XCTestCase {
    func testDisconnectDuringSuspendedStartupPreventsAnyConnection() async throws {
        let load = SuspendedHostLoad()
        var generation = UUID()
        let captured = generation
        var opened: [MacWindowConnectionTarget] = []
        let launch = Task {
            await MacLocalConnectionBootstrap.run(loadHosts: { await load.load() },
                isCurrent: { generation == captured }, open: { opened.append($0) })
        }
        for _ in 0..<500 { if await load.started() { break }; await Task.yield() }
        generation = UUID()
        await load.finish([.thisMac])
        await launch.value
        XCTAssertTrue(opened.isEmpty)
    }
    func testSuspendedStartupSelectsOnlyTheSavedThisMacOrigin() async throws {
        let load = SuspendedHostLoad()
        var opened: [MacWindowConnectionTarget] = []
        let remote = HostRecord(name: "Fixture", origin: try HostOrigin("https://fixture.test"))
        var local = HostRecord.thisMac; local.origin = try HostOrigin("http://127.0.0.1:17893")
        let launch = Task {
            await MacLocalConnectionBootstrap.run(loadHosts: { await load.load() },
                isCurrent: { true }, open: { opened.append($0) })
        }
        for _ in 0..<500 { if await load.started() { break }; await Task.yield() }
        await load.finish([remote, local])
        await launch.value
        XCTAssertEqual(opened, [.connect(local)])
    }
    // BF-2721: startup may show a server instead of This Mac.
    func testServerFirstStartupConnectsOnlyTheSelectedServerWithoutALoopbackRecord() async throws {
        let remote = HostRecord(name: "Fixture", origin: try HostOrigin("https://fixture.test"),
                                hostId: "server:\(UUID().uuidString)")
        var placement = PlacementSettings()
        placement.applied = PlacementSelection(mode: .serverFirst, serverID: remote.id)
        var opened: [MacWindowConnectionTarget] = []
        await MacLocalConnectionBootstrap.run(loadHosts: { [remote] }, isCurrent: { true },
            select: { MacWindowRoute.launchTarget(hosts: $0, placement: placement) },
            open: { opened.append($0) })
        XCTAssertEqual(opened, [.connect(remote)])
    }
    func testUnavailableServerStartupDoesNotConnectToAnAvailableMac() async throws {
        let missing = UUID().uuidString
        let other = HostRecord(name: "Other", origin: try HostOrigin("https://other.test"),
                               hostId: "server:\(UUID().uuidString)")
        var opened: [MacWindowConnectionTarget] = []
        await MacLocalConnectionBootstrap.run(loadHosts: { [other, .thisMac] }, isCurrent: { true },
            select: { MacWindowRoute.launchTarget(hosts: $0, placement: PlacementSettings(), startup: .server(id: missing)) },
            open: { opened.append($0) })
        XCTAssertEqual(opened, [.unavailableServer(.server(id: missing, name: "Selected Server"),
                                                   reason: MacServerWindowPolicy.recordMissing(name: "Selected Server"))])
    }
    func testNoPreferenceStillShowsThisMac() async throws {
        let remote = HostRecord(name: "Fixture", origin: try HostOrigin("https://fixture.test"))
        var opened: [MacWindowConnectionTarget] = []
        await MacLocalConnectionBootstrap.run(loadHosts: { [remote, .thisMac] }, isCurrent: { true },
            open: { opened.append($0) })
        XCTAssertEqual(opened, [.connect(.thisMac)])
    }
    func testFailedOrAnchorlessLoadAndCancelledStartupRemainDisconnected() async throws {
        let remote = HostRecord(name: "Fixture", origin: try HostOrigin("https://fixture.test"))
        let cases: [[HostRecord]?] = [nil, [remote]]
        for records in cases {
            var connected = false
            await MacLocalConnectionBootstrap.run(loadHosts: { records }, isCurrent: { true }, open: { _ in connected = true })
            XCTAssertFalse(connected)
        }
        let load = SuspendedHostLoad()
        var connected = false
        let launch = Task {
            await MacLocalConnectionBootstrap.run(loadHosts: { await load.load() },
                isCurrent: { true }, open: { _ in connected = true })
        }
        for _ in 0..<500 { if await load.started() { break }; await Task.yield() }
        launch.cancel(); await load.finish([.thisMac]); await launch.value
        XCTAssertFalse(connected)
    }
}
