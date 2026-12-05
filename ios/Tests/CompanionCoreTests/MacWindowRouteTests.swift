// The route the Mac chat window shows (BF-2721): which host, how it is
// chosen at launch, and what a server's window does differently.
import XCTest
@testable import CompanionCore

final class MacWindowRouteTests: XCTestCase {
    private func server(id: String = UUID().uuidString, name: String = "Fleet Server",
                        tested: Bool = true) throws -> HostRecord {
        try HostRecord(id: id, name: name, origin: try HostOrigin("https://server.test"),
                       hostId: tested ? "server:\(UUID().uuidString)" : nil)
    }

    // MARK: - The route for a record

    func testThisMacAndAServerBecomeDifferentRoutes() throws {
        XCTAssertEqual(MacWindowRoute.route(for: .thisMac), .thisMac)
        let record = try server(id: "11111111-1111-1111-1111-111111111111")
        XCTAssertEqual(MacWindowRoute.route(for: record), .server(id: "11111111-1111-1111-1111-111111111111", name: "Fleet Server"))
    }

    func testARouteSaysWhichRecordsItShows() throws {
        let record = try server()
        XCTAssertTrue(MacWindowRoute.thisMac.shows(.thisMac))
        XCTAssertFalse(MacWindowRoute.thisMac.shows(record))
        let route = MacWindowRoute.route(for: record)
        XCTAssertTrue(route.shows(record))
        XCTAssertFalse(route.shows(.thisMac))
        XCTAssertFalse(route.shows(try server(name: "Another")))
    }

    func testTheStatusPillNamesAServerAndKeepsThisMacsOwnLabel() {
        XCTAssertEqual(MacWindowRoute.thisMac.endpointLabel(thisMacLabel: "native engine on this Mac"), "native engine on this Mac")
        XCTAssertEqual(MacWindowRoute.server(id: "x", name: "Fleet Server").endpointLabel(thisMacLabel: "http://127.0.0.1:8799"), "Fleet Server")
    }

    // MARK: - The record the window opens on

    func testLaunchFollowsTheAppliedServerFirstPlacement() throws {
        let chosen = try server()
        let other = try server(name: "Other")
        var placement = PlacementSettings()
        placement.applied = PlacementSelection(mode: .serverFirst, serverID: chosen.id)
        XCTAssertEqual(MacWindowRoute.launchRecord(hosts: [.thisMac, other, chosen], placement: placement), chosen)
    }

    func testLaunchKeepsThisMacWhenTheSavedSelectionWasNeverApplied() throws {
        let chosen = try server()
        var placement = PlacementSettings()
        placement.saved = PlacementSelection(mode: .serverFirst, serverID: chosen.id)
        XCTAssertNil(MacWindowRoute.launchRecord(hosts: [.thisMac, chosen], placement: placement))
    }

    func testLaunchKeepsThisMacForEveryOtherPlacement() throws {
        let chosen = try server()
        let cases: [PlacementSelection] = [
            PlacementSelection(),
            PlacementSelection(mode: .macFirst, serverID: chosen.id),
            PlacementSelection(mode: .serverFirst, serverID: nil),
            PlacementSelection(mode: .serverFirst, serverID: UUID().uuidString),
            PlacementSelection(mode: .serverFirst, serverID: HostRecord.localID),
        ]
        for selection in cases {
            var placement = PlacementSettings()
            placement.applied = selection
            XCTAssertNil(MacWindowRoute.launchRecord(hosts: [.thisMac, chosen], placement: placement), "\(selection.mode) \(selection.serverID ?? "-")")
        }
    }

    func testLaunchNeverOpensOnAnUntestedServer() throws {
        let untested = try server(tested: false)
        var placement = PlacementSettings()
        placement.applied = PlacementSelection(mode: .serverFirst, serverID: untested.id)
        XCTAssertNil(MacWindowRoute.launchRecord(hosts: [.thisMac, untested], placement: placement))
    }

    func testExplicitStartupServerDoesNotDependOnPlacement() throws {
        let chosen = try server()
        let choice = MacWindowStartupChoice.server(id: chosen.id)
        let hosts = [HostRecord.thisMac, chosen]
        XCTAssertEqual(MacWindowStartupChoice(storedValue: choice.storedValue), choice)
        XCTAssertEqual(choice.effective(in: hosts), choice)
        XCTAssertEqual(MacWindowRoute.launchRecord(hosts: hosts, placement: PlacementSettings(), startup: choice), chosen)
    }

    func testExplicitThisMacOverridesAppliedServerFirst() throws {
        let chosen = try server()
        let hosts = [HostRecord.thisMac, chosen]
        var placement = PlacementSettings()
        placement.applied = PlacementSelection(mode: .serverFirst, serverID: chosen.id)
        XCTAssertEqual(MacWindowStartupChoice(storedValue: MacWindowStartupChoice.thisMac.storedValue), .thisMac)
        XCTAssertNil(MacWindowRoute.launchRecord(hosts: hosts, placement: placement, startup: .thisMac))
    }

    func testUnavailableExplicitStartupServerShowsAndOpensThisMac() throws {
        let placed = try server()
        let untested = try server(tested: false)
        let invalid = try server(id: "invalid-record-id")
        let hosts = [HostRecord.thisMac, placed, untested, invalid]
        var placement = PlacementSettings()
        placement.applied = PlacementSelection(mode: .serverFirst, serverID: placed.id)
        XCTAssertEqual(MacWindowRoute.startupServers(in: hosts), [placed])
        for id in [UUID().uuidString, untested.id, invalid.id] {
            let choice = MacWindowStartupChoice.server(id: id)
            XCTAssertEqual(choice.effective(in: hosts), .thisMac)
            XCTAssertNil(MacWindowRoute.launchRecord(hosts: hosts, placement: placement, startup: choice))
        }
    }

    // MARK: - The servers the Fleet menu can switch to

    func testTheSwitchMenuListsTestedServersInNameOrder() throws {
        let zulu = try server(name: "Zulu")
        let alpha = try server(name: "alpha")
        let untested = try server(name: "Middle", tested: false)
        XCTAssertEqual(
            MacWindowRoute.switchableServers(in: [.thisMac, zulu, alpha, untested]).map(\.name),
            ["alpha", "Zulu"]
        )
    }

    func testNamesThatDifferOnlyByCaseKeepTheirIdOrder() throws {
        let first = try server(id: "11111111-1111-1111-1111-111111111111", name: "Fleet")
        let second = try server(id: "22222222-2222-2222-2222-222222222222", name: "fleet")
        XCTAssertEqual(MacWindowRoute.switchableServers(in: [second, first]).map(\.id), [first.id, second.id])
    }

    func testTheSwitchMenuIsEmptyWithOnlyThisMac() {
        XCTAssertTrue(MacWindowRoute.switchableServers(in: [.thisMac]).isEmpty)
    }

    // MARK: - What the switch menu calls a server

    func testAServerThatSharesANameIsListedWithItsAddress() throws {
        let first = try server(id: "11111111-1111-1111-1111-111111111111", name: "Fleet")
        let second = try server(id: "22222222-2222-2222-2222-222222222222", name: "fleet")
        let hosts: [HostRecord] = [.thisMac, first, second]
        let label = MacWindowRoute.menuLabel(first, in: hosts)
        XCTAssertEqual(label, "Fleet (\(first.origin.url.absoluteString))")
        XCTAssertEqual(MacWindowRoute.menuLabel(second, in: hosts), "fleet (\(second.origin.url.absoluteString))")
    }

    func testANameNoOtherListedServerSharesStaysAlone() throws {
        let fleet = try server(name: "Fleet")
        let other = try server(name: "Other")
        XCTAssertEqual(MacWindowRoute.menuLabel(fleet, in: [.thisMac, fleet, other]), "Fleet")
        XCTAssertEqual(MacWindowRoute.menuLabel(fleet, in: [.thisMac, fleet]), "Fleet")
    }

    func testAnUntestedServerWithTheSameNameDoesNotForceAnAddress() throws {
        let listed = try server(name: "Fleet")
        let untested = try server(name: "Fleet", tested: false)
        XCTAssertEqual(MacWindowRoute.menuLabel(listed, in: [.thisMac, listed, untested]), "Fleet")
    }

    // MARK: - What ends a server connection

    func testARefusedCredentialEndsTheConnectionAndANetworkFailureRetries() {
        XCTAssertTrue(MacServerWindowPolicy.endsConnection(after: APIError.status(code: 401, message: nil)))
        XCTAssertTrue(MacServerWindowPolicy.endsConnection(after: APIError.status(code: 403, message: nil)))
        XCTAssertFalse(MacServerWindowPolicy.endsConnection(after: APIError.status(code: 503, message: nil)))
        XCTAssertFalse(MacServerWindowPolicy.endsConnection(after: APIError.status(code: 404, message: nil)))
        XCTAssertFalse(MacServerWindowPolicy.endsConnection(after: APIError.transport("The server could not be reached.")))
        XCTAssertTrue(MacServerWindowPolicy.endsConnection(after: SavedHostError.differentOrigin))
    }

    func testTheSentencesNameWhatToDo() {
        XCTAssertEqual(MacServerWindowPolicy.credentialRefused(name: "Fleet Server"),
                       "Fleet Server refused this Mac's saved token.\u{00A0} Test the server in Settings, then show it in the window again.")
        XCTAssertFalse(MacServerWindowPolicy.credentialMissing.isEmpty)
        XCTAssertFalse(MacServerWindowPolicy.addressInvalid.isEmpty)
    }

    // MARK: - What one connection does

    func testThisMacKeepsEverythingItDid() {
        let plan = MacWindowConnectionPlan(route: .thisMac)
        XCTAssertTrue(plan.wantsScreenFrames)
        for error in [APIError.status(code: 401, message: nil), APIError.status(code: 403, message: nil),
                      APIError.transport("offline"), SavedHostError.differentOrigin] as [Error] {
            XCTAssertNil(plan.terminalFailure(after: error), "This Mac retries every failure, as it always has: \(error)")
        }
    }

    func testAServerIsAskedForNoScreenFrames() {
        XCTAssertFalse(MacWindowConnectionPlan(route: .server(id: "x", name: "Fleet Server")).wantsScreenFrames)
    }

    func testAServerStopsOnARefusedCredentialAndRetriesTheNetwork() {
        let plan = MacWindowConnectionPlan(route: .server(id: "x", name: "Fleet Server"))
        let refused = MacServerWindowPolicy.credentialRefused(name: "Fleet Server")
        XCTAssertEqual(plan.terminalFailure(after: APIError.status(code: 401, message: nil)), refused)
        XCTAssertEqual(plan.terminalFailure(after: APIError.status(code: 403, message: nil)), refused)
        XCTAssertEqual(plan.terminalFailure(after: SavedHostError.differentOrigin), MacServerWindowPolicy.addressInvalid)
        for error in [APIError.status(code: 503, message: nil), APIError.status(code: 500, message: nil),
                      APIError.transport("The server could not be reached.")] as [Error] {
            XCTAssertNil(plan.terminalFailure(after: error), "a server still retries this: \(error)")
        }
    }
}
