import Foundation
import XCTest
@testable import CompanionCore

final class MacAutomationPanelTests: XCTestCase {
    func testAnEmptyDatabaseHasNoSavedWebhooks() async throws {
        let database = try DatabaseService(path: ":memory:")
        let rows = try await database.loadSavedWebhookSummaries()
        XCTAssertTrue(rows.isEmpty)
    }

    func testImportedWebhookSummariesContainOnlySavedIdentityAndState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let bots = #"[{"id":"fixture-bot","threadId":"fixture-thread","name":"Builder","createdAt":1700000000000}]"#
        try Data(bots.utf8).write(to: root.appendingPathComponent("bots.json"))
        let source = """
        {
          "webhooks": [
            {
              "id": "second", "endpointId": "fixture-endpoint-2", "name": "Incident Updated",
              "botId": "fixture-bot", "enabled": false, "createdAt": 1700000020000
            },
            {
              "id": "first", "endpointId": "fixture-endpoint-1", "name": "Release Event",
              "botId": "fixture-bot", "prompt": "Fixture-only prompt", "secretHash": "fixture-only-hash",
              "enabled": true, "createdAt": 1700000010000
            }
          ]
        }
        """
        try Data(source.utf8).write(to: root.appendingPathComponent("webhooks.json"))

        let selected = try DatabaseService(path: ":memory:")
        let other = try DatabaseService(path: ":memory:")
        _ = try await StoreImporter().importStore(from: root, into: selected)
        let before = try await selected.loadWebhooks()
        let rows = try await selected.loadSavedWebhookSummaries()
        XCTAssertEqual(rows, [
            .init(id: "first", name: "Release Event", botId: "fixture-bot", savedEnabled: true),
            .init(id: "second", name: "Incident Updated", botId: "fixture-bot", savedEnabled: false),
        ])
        XCTAssertEqual(Set(Mirror(reflecting: try XCTUnwrap(rows.first)).children.compactMap(\.label)),
                       ["id", "name", "botId", "savedEnabled"])
        let after = try await selected.loadWebhooks()
        let unselected = try await other.loadSavedWebhookSummaries()
        XCTAssertEqual(after, before)
        XCTAssertTrue(unselected.isEmpty)
    }

    func testOnlyConnectedHarnessCanManageWebhooksAndResourceTriggers() throws {
        let generation = UUID()
        let server = MacWindowRoute.server(id: "fixture", name: "Fixture")
        let native = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: generation, hasSelectedNativeStore: true, hasHarness: false
        ))
        XCTAssertEqual(native.source, .savedWebhooks)
        XCTAssertFalse(native.canManage)
        XCTAssertNil(MacAutomationPanelTarget(
            route: server, generation: generation, hasSelectedNativeStore: true, hasHarness: false
        ))
        XCTAssertNil(MacAutomationPanelTarget(
            route: .thisMac, generation: generation, hasSelectedNativeStore: false, hasHarness: false
        ))

        let hosted = try XCTUnwrap(MacAutomationPanelTarget(
            route: server, generation: generation, hasSelectedNativeStore: true, hasHarness: true
        ))
        let loopback = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: generation, hasSelectedNativeStore: false, hasHarness: true
        ))
        XCTAssertTrue(hosted.canManage)
        XCTAssertTrue(loopback.canManage)
    }

    func testSupersededReadsCannotPublishAcrossRequestsHostsOrReconnects() throws {
        let native = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: UUID(), hasSelectedNativeStore: true, hasHarness: false
        ))
        let hosted = try XCTUnwrap(MacAutomationPanelTarget(
            route: .server(id: "other", name: "Other"), generation: UUID(), hasSelectedNativeStore: false, hasHarness: true
        ))
        let reconnected = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: UUID(), hasSelectedNativeStore: true, hasHarness: false
        ))
        let oldNative = MacAutomationPanelRead(target: native)
        let newNative = MacAutomationPanelRead(target: native)
        let hostedRead = MacAutomationPanelRead(target: hosted)
        XCTAssertFalse(oldNative.canPublish(on: native, latest: newNative))
        XCTAssertFalse(oldNative.canPublish(on: hosted, latest: hostedRead))
        XCTAssertFalse(oldNative.canPublish(on: reconnected, latest: oldNative))
        XCTAssertFalse(oldNative.canPublish(on: nil, latest: oldNative))
        XCTAssertFalse(oldNative.canPublish(on: native, latest: nil))
        XCTAssertTrue(newNative.canPublish(on: native, latest: newNative))
        XCTAssertTrue(hostedRead.canPublish(on: hosted, latest: hostedRead))
    }

    func testSavedRowsCannotMarkHostedRowsLoadedOnTheSameRouteAndGeneration() throws {
        let generation = UUID()
        let saved = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: generation, hasSelectedNativeStore: true, hasHarness: false
        ))
        let harness = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: generation, hasSelectedNativeStore: false, hasHarness: true
        ))
        var requests = MacAutomationPanelRequests()
        let savedRead = try XCTUnwrap(requests.beginRead(on: saved))
        XCTAssertTrue(requests.didLoad(savedRead, on: saved))
        XCTAssertTrue(requests.hasLoaded(on: saved))
        XCTAssertFalse(requests.hasLoaded(on: harness))
        XCTAssertNil(requests.beginMutation(on: saved, rowID: "shared"))

        let harnessRead = try XCTUnwrap(requests.beginRead(on: harness))
        requests.finishRead(savedRead)
        XCTAssertFalse(requests.didLoad(savedRead, on: harness))
        XCTAssertTrue(requests.didLoad(harnessRead, on: harness))
        XCTAssertTrue(requests.hasLoaded(on: harness))
        XCTAssertFalse(requests.hasLoaded(on: saved))

        requests = MacAutomationPanelRequests()
        XCTAssertFalse(requests.hasLoaded(on: harness))
        XCTAssertFalse(requests.canPublish(harnessRead, on: harness))
    }

    func testOverlappingMutationsAndDeliveryRefreshReplaceOneStaleListRead() throws {
        let target = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: UUID(), hasSelectedNativeStore: false, hasHarness: true
        ))
        var requests = MacAutomationPanelRequests()
        let stale = try XCTUnwrap(requests.beginRead(on: target))
        let update = try XCTUnwrap(requests.beginMutation(on: target, rowID: "updated"))
        let testDelivery = try XCTUnwrap(requests.beginMutation(on: target, rowID: "tested"))
        XCTAssertNil(requests.beginMutation(on: target, rowID: "updated"))
        XCTAssertFalse(requests.canPublish(stale, on: target))
        XCTAssertNil(requests.beginRead(on: target))
        XCTAssertTrue(requests.canApply(testDelivery, on: target))
        XCTAssertNil(requests.finishMutation(testDelivery, on: target, refresh: true))
        XCTAssertTrue(requests.canApply(update, on: target))
        let refreshed = try XCTUnwrap(requests.finishMutation(update, on: target, refresh: false))

        requests.finishRead(stale)
        XCTAssertTrue(requests.isReading(on: target))
        XCTAssertFalse(requests.didLoad(stale, on: target))
        XCTAssertTrue(requests.didLoad(refreshed, on: target))
        XCTAssertNil(requests.finishMutation(testDelivery, on: target, refresh: true))
        requests.finishRead(refreshed)
        XCTAssertFalse(requests.isReading(on: target))
    }

    func testCancelledMutationRefreshesItsHostWithoutTakingOverAReplacementPanel() throws {
        let first = try XCTUnwrap(MacAutomationPanelTarget(
            route: .thisMac, generation: UUID(), hasSelectedNativeStore: false, hasHarness: true
        ))
        let replacement = try XCTUnwrap(MacAutomationPanelTarget(
            route: .server(id: "replacement", name: "Replacement Server"), generation: UUID(),
            hasSelectedNativeStore: false, hasHarness: true
        ))
        var requests = MacAutomationPanelRequests()
        let cancelled = try XCTUnwrap(requests.beginMutation(on: first, rowID: "same-row"))
        let refresh = try XCTUnwrap(requests.finishMutation(cancelled, on: first, refresh: true))
        XCTAssertFalse(requests.canApply(cancelled, on: first))
        let late = try XCTUnwrap(requests.beginMutation(on: first, rowID: "same-row"))
        let latest = try XCTUnwrap(requests.beginRead(on: replacement))

        requests.finishRead(refresh)
        XCTAssertNil(requests.finishMutation(late, on: replacement, refresh: true))
        XCTAssertFalse(requests.canApply(late, on: replacement))
        XCTAssertTrue(requests.canPublish(latest, on: replacement))
    }
}
