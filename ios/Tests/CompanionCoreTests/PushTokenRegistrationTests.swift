import XCTest
@testable import CompanionCore

final class PushTokenRegistrationTests: XCTestCase {
    private let deviceToken = String(repeating: "ab", count: 32)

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

    func testForgettingServerLeavesMacRegistrationIntact() {
        var receipts = PushTokenRegistration()
        receipts.recordSuccess(deviceToken, pairingID: "mac")
        receipts.recordSuccess(deviceToken, pairingID: "bridge")
        receipts.forget(pairingID: "bridge")

        XCTAssertFalse(receipts.shouldPost(deviceToken, pairingID: "mac"))
        XCTAssertTrue(receipts.shouldPost(deviceToken, pairingID: "bridge"))
    }
}
