import XCTest
@testable import CompanionCore

final class PushTokenRegistrationTests: XCTestCase {
    private let deviceToken = String(repeating: "ab", count: 32)

    @MainActor
    func testPushToStartBeforePairingReplaysOnConnectAndAfterFailure() async {
        let registration = PushToStartRegistration()
        var host: String?
        var sent: [String] = []
        func post(_ value: String) async throws {
            guard let host else { return }
            XCTAssertEqual(value, deviceToken)
            sent.append(host)
            if sent.count == 1 { throw URLError(.timedOut) }
        }
        await registration.synchronize(postToLivePairing: post)
        await registration.synchronize(token: deviceToken, postToLivePairing: post)
        XCTAssertTrue(sent.isEmpty)
        host = "mac"
        await registration.synchronize(postToLivePairing: post)
        XCTAssertEqual(sent, ["mac"])
        await registration.synchronize(postToLivePairing: post)
        host = "server"
        await registration.synchronize(postToLivePairing: post)
        XCTAssertEqual(sent, ["mac", "mac", "server"])
    }

    @MainActor
    func testPushToStartCoalescesRotationAndRechecksLiveHostAfterOldUnauthorizedResponse() async {
        let registration = PushToStartRegistration()
        let newest = String(repeating: "cd", count: 32)
        var host = "mac"
        var sent: [String] = []
        await registration.synchronize(token: deviceToken) { value in
            sent.append(host)
            if sent.count == 1 {
                XCTAssertEqual(value, deviceToken)
                host = "server"
                await registration.synchronize { _ in XCTFail("Parallel reconnect") }
                await registration.synchronize(token: String(repeating: "99", count: 32)) { _ in
                    XCTFail("Parallel rotation")
                }
                await registration.synchronize(token: newest) { _ in XCTFail("Parallel rotation") }
                throw APIError.status(code: 401, message: "Former pairing")
            }
            XCTAssertEqual(value, newest)
        }
        XCTAssertEqual(sent, ["mac", "server"])
        await registration.synchronize(token: newest) { _ in XCTFail("Duplicate initial token") }
    }

    func testMacAndBridgeEachNeedOneSuccessfulRegistrationAcrossLaunches() throws {
        let mac = Connection(id: "mac", name: "Mac", host: "mac.example", port: 8810)
        let serverEndpoint = try XCTUnwrap(CompanionEndpoint.direct(host: "server.example", port: 8810, priority: 0))
        let server = Connection(
            id: "bridge", name: "Server", host: serverEndpoint.host, port: serverEndpoint.port,
            activeEndpoint: serverEndpoint, endpoints: [serverEndpoint]
        )
        var paired = mac
        paired.bridgeConnection = server
        let macClient = CompanionClient(connection: paired, token: nil)
        let serverClient = CompanionClient(connection: paired.dialing(serverEndpoint), token: nil)
        let macID = macClient.connection.id
        let serverID = serverClient.connection.id
        XCTAssertEqual(serverClient.connection.baseURL, serverEndpoint.baseURL)
        XCTAssertNotEqual(macID, serverID)

        var receipts = PushTokenRegistration()
        XCTAssertTrue(receipts.shouldPost(deviceToken, pairingID: macID))
        receipts.recordSuccess(deviceToken, pairingID: macID)
        XCTAssertTrue(receipts.shouldPost(deviceToken, pairingID: serverID))
        receipts.recordSuccess(deviceToken, pairingID: serverID)

        let data = try JSONEncoder().encode(receipts)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(deviceToken))
        let restored = try JSONDecoder().decode(PushTokenRegistration.self, from: data)
        XCTAssertFalse(restored.shouldPost(deviceToken, pairingID: macID))
        XCTAssertFalse(restored.shouldPost(deviceToken, pairingID: serverID))
    }

    func testRotatedTokenCanRetryUntilItsOwnPairingAcknowledgesIt() {
        var receipts = PushTokenRegistration()
        let rotatedToken = String(repeating: "cd", count: 32)
        receipts.recordSuccess(deviceToken, pairingID: "mac")
        receipts.recordSuccess(deviceToken, pairingID: "bridge")
        XCTAssertTrue(receipts.shouldPost(rotatedToken, pairingID: "bridge"))
        receipts.recordSuccess(rotatedToken, pairingID: "bridge")

        XCTAssertFalse(receipts.shouldPost(rotatedToken, pairingID: "bridge"))
        XCTAssertTrue(receipts.shouldPost(rotatedToken, pairingID: "mac"))
    }

    func testForgettingServerClearsItsDialedRoutesAndLeavesMacRegistrationIntact() throws {
        let token = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "")
        let first = try XCTUnwrap(CompanionEndpoint.direct(host: "bridge.example", port: 8810, priority: 0))
        let second = try XCTUnwrap(CompanionEndpoint.direct(host: "bridge-backup.example", port: 8810, priority: 1))
        let server = Connection(
            name: "Fixture Server", host: first.host, port: first.port, activeEndpoint: first, endpoints: [first, second]
        )
        let mac = Connection(name: "Fixture Mac", host: "mac.example", port: 8810, bridge: server)
        let macID = CompanionClient(connection: mac, token: nil).connection.id
        let firstDial = CompanionClient(connection: mac.dialing(first), token: nil).connection
        let secondDial = CompanionClient(connection: mac.dialing(second), token: nil).connection
        let savedBridgeID = try XCTUnwrap(mac.bridgeConnection?.id)
        XCTAssertEqual(firstDial.baseURL, first.baseURL)
        XCTAssertEqual(secondDial.baseURL, second.baseURL)
        XCTAssertEqual(firstDial.id, savedBridgeID)
        XCTAssertEqual(secondDial.id, savedBridgeID)
        XCTAssertNotEqual(macID, savedBridgeID)

        var receipts = PushTokenRegistration()
        receipts.recordSuccess(token, pairingID: macID)
        receipts.recordSuccess(token, pairingID: firstDial.id)
        XCTAssertFalse(receipts.shouldPost(token, pairingID: secondDial.id))
        receipts.forget(pairingID: savedBridgeID)

        XCTAssertFalse(receipts.shouldPost(token, pairingID: macID))
        XCTAssertTrue(receipts.shouldPost(token, pairingID: firstDial.id))
        XCTAssertTrue(receipts.shouldPost(token, pairingID: secondDial.id))
    }
}
