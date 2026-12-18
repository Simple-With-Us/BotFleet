import Foundation
import XCTest
@testable import CompanionCore

@MainActor
final class MacApprovalLinkTests: XCTestCase {
    func testOffByDefaultAndOnlyMatchingAuthenticatedLinkIsOn() async throws {
        let fixture = RelayFixture()
        let off = try await MacApprovalLink.read(fixture.hosts(), isCurrent: { true })
        XCTAssertEqual(off, .disabled)

        let on = try await MacApprovalLink.enable(fixture.hosts(), registerTokens: { .pushToStart }, isCurrent: { true })
        XCTAssertEqual(on, .enabled)
        let writes = await fixture.writes
        XCTAssertEqual(writes, [.mac(.pushToStart), .bridge])
        let wrongDevice = try await MacApprovalLink.read(fixture.hosts(macDeviceID: "different"), isCurrent: { true })
        let wrongOrigin = try await MacApprovalLink.read(fixture.hosts(origin: "https://different.example"), isCurrent: { true })
        XCTAssertEqual(wrongDevice, .incomplete)
        XCTAssertEqual(wrongOrigin, .incomplete)
    }

    func testTamperedMacProofAndBridgeEchoFailClosed() async throws {
        for field in [RelayFixture.Tamper.macProof, .macIdentity, .macOrigin, .bridgeGrant] {
            let fixture = RelayFixture(tamper: field)
            do {
                _ = try await MacApprovalLink.enable(fixture.hosts(), registerTokens: { .alert }, isCurrent: { true })
                XCTFail("Expected a malformed enrollment to fail")
            } catch let error as MacApprovalLink.Failure {
                XCTAssertEqual(error, .invalidReceipt)
            }
            let writes = await fixture.writes
            XCTAssertEqual(writes, field == .bridgeGrant ? [.mac(.alert), .bridge] : [.mac(.alert)])
        }
    }

    func testEnableRequiresTheExactEnrolledGrantOnFinalRead() async throws {
        let fixture = RelayFixture(tamper: .replacedGrant)
        do {
            _ = try await MacApprovalLink.enable(fixture.hosts(), registerTokens: { .alert }, isCurrent: { true })
            XCTFail("Expected setup to refuse a replaced grant")
        } catch let error as MacApprovalLink.Failure {
            XCTAssertEqual(error, .invalidReceipt)
        }
        let current = try await MacApprovalLink.read(fixture.hosts(), isCurrent: { true })
        XCTAssertEqual(current, .enabled)
    }

    func testFailedBridgeEnableLeavesAnIncompleteLinkAndCanRetry() async throws {
        let fixture = RelayFixture(failBridgeEnableOnce: true)
        do {
            _ = try await MacApprovalLink.enable(fixture.hosts(), registerTokens: { .alert }, isCurrent: { true })
            XCTFail("Expected the failed bridge request to stop setup")
        } catch RelayFixture.Failure.offline {}
        let partial = try await MacApprovalLink.read(fixture.hosts(), isCurrent: { true })
        XCTAssertEqual(partial, .incomplete)
        let retried = try await MacApprovalLink.enable(fixture.hosts(), registerTokens: { .alert }, isCurrent: { true })
        XCTAssertEqual(retried, .enabled)
    }

    func testDisableReachesBothHostsAndVerifiesOnlyBothReceipts() async throws {
        let fixture = RelayFixture(enabled: true, failMacDisableOnce: true)
        let partial = try await MacApprovalLink.disable(fixture.hosts(), isCurrent: { true })
        XCTAssertEqual(partial, .incomplete)
        let first = await fixture.writes
        XCTAssertTrue(first.contains(.disableMac))
        XCTAssertTrue(first.contains(.disableBridge))

        let disabled = try await MacApprovalLink.disable(fixture.hosts(), isCurrent: { true })
        XCTAssertEqual(disabled, .disabled)
        let again = try await MacApprovalLink.read(fixture.hosts(), isCurrent: { true })
        XCTAssertEqual(again, .disabled)
    }

    func testPairingReplacementBetweenWritesPreventsBridgeMutation() async throws {
        let scope = FixtureScope()
        let fixture = RelayFixture(onMacEnable: { scope.current = false })
        do {
            _ = try await MacApprovalLink.enable(fixture.hosts(), registerTokens: { .alert }, isCurrent: { scope.current })
            XCTFail("Never send the Mac proof after pairing changes")
        } catch is CancellationError {}
        let writes = await fixture.writes
        XCTAssertEqual(writes, [.mac(.alert)])
    }

    func testCancellationAfterTokenPreparationPreventsEitherEnable() async throws {
        let fixture = RelayFixture()
        let action = Task {
            try await MacApprovalLink.enable(fixture.hosts(), registerTokens: {
                withUnsafeCurrentTask { $0?.cancel() }
                return .alert
            }, isCurrent: { true })
        }
        do {
            _ = try await action.value
            XCTFail("Cancelled setup must not enable a host")
        } catch is CancellationError {}
        let writes = await fixture.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testCanonicalOriginAndWireFieldsAreRoleSpecific() throws {
        let origin = try XCTUnwrap(MacApprovalLink.canonicalBridgeOrigin("https://Bridge.Example:8443/"))
        XCTAssertEqual(origin, "https://bridge.example:8443")
        XCTAssertNil(MacApprovalLink.canonicalBridgeOrigin("http://bridge.example"))
        XCTAssertNil(MacApprovalLink.canonicalBridgeOrigin("https://bridge.example/another-path"))
        let encoder = JSONEncoder()
        let mac = try encoder.encode(MacApprovalLink.Change.enableMac(bridgeOrigin: origin, tokenKind: .pushToStart))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: mac) as? NSDictionary, [
            "enabled": true, "bridgeOrigin": origin, "tokenKind": "push-to-start",
        ] as NSDictionary)
        let bridge = try encoder.encode(MacApprovalLink.Change.enableBridge(
            macDeviceID: RelayFixture.macID, grantHash: RelayFixture.hash, deviceProof: RelayFixture.proof
        ))
        XCTAssertEqual(try JSONSerialization.jsonObject(with: bridge) as? NSDictionary, [
            "enabled": true, "macDeviceId": RelayFixture.macID, "grantHash": RelayFixture.hash, "deviceProof": RelayFixture.proof,
        ] as NSDictionary)
    }

    func testClientRefusesAReceiptForAnotherOrigin() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WrongRelayOriginProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let connection = try XCTUnwrap(Connection.parse("https://mac.example"))
        let client = CompanionClient(connection: connection, token: "fixture-token", session: session)
        do {
            _ = try await client.macApprovalLink(.disable)
            XCTFail("Expected the exact response URL to be enforced")
        } catch let error as SavedHostError {
            XCTAssertEqual(error, .differentOrigin)
        }
    }
}

@MainActor private final class FixtureScope { var current = true }

private actor RelayFixture {
    static let origin = "https://bridge.example:8443"
    static let macID = "paired-mac-device"
    static let hash = String(repeating: "a", count: 64)
    static let proof = String(repeating: "b", count: 64)

    enum Failure: Error { case offline, unexpectedRequest }
    enum Tamper { case macProof, macIdentity, macOrigin, bridgeGrant, replacedGrant }
    enum Write: Equatable { case mac(MacApprovalLink.TokenKind), bridge, disableMac, disableBridge }

    private let tamper: Tamper?
    private let onMacEnable: (@MainActor @Sendable () -> Void)?
    private var macEnabled: Bool
    private var bridgeEnabled: Bool
    private var failBridgeEnableOnce: Bool
    private var failMacDisableOnce: Bool
    private(set) var writes: [Write] = []

    init(enabled: Bool = false, tamper: Tamper? = nil, failBridgeEnableOnce: Bool = false,
         failMacDisableOnce: Bool = false, onMacEnable: (@MainActor @Sendable () -> Void)? = nil) {
        self.macEnabled = enabled
        self.bridgeEnabled = enabled
        self.tamper = tamper
        self.failBridgeEnableOnce = failBridgeEnableOnce
        self.failMacDisableOnce = failMacDisableOnce
        self.onMacEnable = onMacEnable
    }

    nonisolated func hosts(origin: String = RelayFixture.origin, macDeviceID: String = RelayFixture.macID) -> MacApprovalLink.Hosts {
        MacApprovalLink.Hosts(mac: { try await self.mac($0) }, bridge: { try await self.bridge($0) },
                              bridgeOrigin: origin, macDeviceID: macDeviceID)
    }

    private func mac(_ change: MacApprovalLink.Change?) async throws -> MacApprovalLink.Reply {
        switch change {
        case .enableMac(let origin, let tokenKind):
            guard origin == Self.origin else { throw Failure.unexpectedRequest }
            writes.append(.mac(tokenKind))
            macEnabled = true
            await onMacEnable?()
            return try receipt(enabled: true, id: tamper == .macIdentity ? "wrong" : Self.macID,
                               origin: tamper == .macOrigin ? "https://wrong.example" : Self.origin,
                               proof: tamper == .macProof ? "BAD" : Self.proof)
        case .disable:
            writes.append(.disableMac)
            if failMacDisableOnce {
                failMacDisableOnce = false
                throw Failure.offline
            }
            macEnabled = false
        case nil: break
        default: throw Failure.unexpectedRequest
        }
        return try receipt(enabled: macEnabled, hash: currentHash, origin: Self.origin)
    }

    private func bridge(_ change: MacApprovalLink.Change?) throws -> MacApprovalLink.Reply {
        switch change {
        case .enableBridge(let macID, let hash, let proof):
            guard macID == Self.macID, hash == Self.hash, proof == Self.proof else { throw Failure.unexpectedRequest }
            writes.append(.bridge)
            if failBridgeEnableOnce {
                failBridgeEnableOnce = false
                throw Failure.offline
            }
            bridgeEnabled = true
            return try receipt(enabled: true, hash: tamper == .bridgeGrant ? Self.proof : Self.hash)
        case .disable:
            writes.append(.disableBridge)
            bridgeEnabled = false
        case nil: break
        default: throw Failure.unexpectedRequest
        }
        return try receipt(enabled: bridgeEnabled, hash: currentHash)
    }

    private var currentHash: String {
        tamper == .replacedGrant && bridgeEnabled ? Self.proof : Self.hash
    }

    private func receipt(enabled: Bool, id: String = RelayFixture.macID, hash: String = RelayFixture.hash,
                         origin: String? = nil, proof: String? = nil) throws -> MacApprovalLink.Reply {
        var object: [String: Any] = ["enabled": enabled]
        if enabled {
            object["macDeviceId"] = id
            object["grantHash"] = hash
            object["bridgeOrigin"] = origin
            object["deviceProof"] = proof
        }
        return try JSONDecoder().decode(MacApprovalLink.Reply.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

private final class WrongRelayOriginProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = URL(string: "https://different.example/api/companion/mac-approval-link")!
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"enabled":false}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
