import Foundation
import Testing
@testable import CompanionCore

struct ApprovalGateFixture: Sendable {
    static let bridge = "https://companion.example.com"
    static let pin = "server:01ee2457-b90b-406a-882c-c03a0d05c31f"
    let directory: URL
    let store: HostStore
    let host: HostRecord
    let capture: Capture
    let relay: NativeMacApprovalRelay

    struct Tokens: HostTokenStore {
        func read(for host: HostRecord) throws -> HostGateCredential? {
            try HostGateCredential(origin: host.origin, token: RedactedSecret("fixture-gate"))
        }
        func write(_ token: RedactedSecret, for host: HostRecord) throws { throw SavedHostError.invalidRecord }
        func remove(recordID: String) throws { throw SavedHostError.invalidRecord }
    }

    actor Capture {
        var events: [Data] = []
        var requests = 0
        var waiting = false
        var released = false
        var pin = ApprovalGateFixture.pin

        func pause() { waiting = true }
        func resume() { released = true }
        func replacePin() { pin = "server:\(UUID().uuidString)" }

        func handle(_ request: URLRequest) async throws -> Data {
            requests += 1
            guard let url = request.url, url.host == "gate.example.com", url.scheme == "https",
                  request.value(forHTTPHeaderField: "x-botfleet-gate-token") == "fixture-gate",
                  request.value(forHTTPHeaderField: "Authorization") == nil else { throw SavedHostError.invalidOrigin }
            switch (request.httpMethod, url.path) {
            case ("GET", "/api/health"):
                while waiting && !released { try await Task.sleep(for: .milliseconds(5)) }
                return Data(#"{"app":"botfleet","ready":true,"hostId":"\#(pin)"}"#.utf8)
            case ("GET", "/api/companion/bridge/endpoints"):
                return Data(#"{"endpoints":[{"url":"https://companion.example.com","kind":"hosted","priority":0}]}"#.utf8)
            case ("POST", "/api/companion/bridge/mac-approval"):
                events.append(try #require(request.httpBody))
                return Data(#"{"ok":true}"#.utf8)
            default: throw SavedHostError.invalidOrigin
            }
        }
    }

    static func make() async throws -> Self {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = HostStore(fileURL: directory.appendingPathComponent("hosts.json"))
        let host = HostRecord(name: "Fixture", origin: try HostOrigin("https://gate.example.com"), hostId: pin)
        try await store.upsert(host)
        let capture = Capture()
        let relay = NativeMacApprovalRelay(store: store, tokens: Tokens(), schedule: { request in
            Task { _ = try? await capture.handle(request) }
        }) { try await capture.handle($0) }
        return Self(directory: directory, store: store, host: host, capture: capture, relay: relay)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: directory) }
}

struct NativeMacApprovalRelayTests {
    private static let push = String(repeating: "d3", count: 32)
    private let enable = #"{"enabled":true,"bridgeOrigin":"https://companion.example.com","tokenKind":"alert"}"#
    private let off = #"{"enabled":false}"#

    private func request(_ body: String? = nil, token: String = "fixture-phone",
                         path: String = "mac-approval-link") -> CompanionHTTPRequest {
        CompanionHTTPRequest(method: body == nil ? "GET" : "POST", path: "/api/companion/\(path)",
                             headers: ["Authorization": "Bearer \(token)"], body: body.map { Data($0.utf8) })
    }

    private func server(_ gate: ApprovalGateFixture, seed: Bool = true) throws -> NativeCompanionServer {
        NativeCompanionServer(database: try DatabaseService(path: ":memory:"),
                              pairedTokens: seed ? ["fixture-phone", "other-phone"] : [],
                              deviceStoreURL: gate.directory.appendingPathComponent("devices.json"),
                              approvalRelay: gate.relay)
    }

    private func register(_ server: NativeCompanionServer) async throws {
        let body = #"{"token":"\#(Self.push.uppercased())"}"#
        try #require(await server.handleRequest(request(body, path: "push-token")).statusCode == 200)
    }

    @Test func requiresTwoIndependentPairingsAndOnlyReturnsProofOnEnable() async throws {
        let gate = try await ApprovalGateFixture.make()
        defer { gate.cleanUp() }
        let first = try server(gate)
        #expect(await first.handleRequest(request()).bodyString == off)
        #expect(await first.handleRequest(request(enable, token: "unknown")).statusCode == 401)
        #expect(await first.handleRequest(request(enable)).statusCode == 409)
        try await register(first)
        for invalid in [enable.replacingOccurrences(of: "companion", with: String(repeating: "a", count: 321)),
                        enable.replacingOccurrences(of: "alert", with: String(repeating: "a", count: 17))] {
            let response = await first.handleRequest(request(invalid))
            #expect(response.statusCode == 400)
            #expect(response.bodyString.contains("approval_link_field_too_long"))
        }
        for invalid in [#"{"enabled":1}"#, #"{"enabled":false,"grant":"x"}"#,
                        enable.replacingOccurrences(of: "https://", with: "http://"),
                        enable.replacingOccurrences(of: ".com", with: ".com/other"),
                        enable.replacingOccurrences(of: "alert", with: "unknown")] {
            #expect(await first.handleRequest(request(invalid)).statusCode == 400)
        }
        #expect(await gate.capture.requests == 0)
        let foreign = enable.replacingOccurrences(of: "companion.example.com", with: "untrusted.example.com")
        #expect(await first.handleRequest(request(foreign)).statusCode == 409)
        #expect(await gate.capture.requests == 2)
        let response = await first.handleRequest(request(enable))
        try #require(response.statusCode == 200)
        let fields = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let hash = try #require(fields["grantHash"] as? String)
        let proof = CompanionDeviceRegistry.tokenHash(for: "bf-relay-device-v1\n\(hash)\n\(Self.push)")
        #expect(fields["deviceProof"] as? String == proof)
        #expect(fields["bridgeOrigin"] as? String == ApprovalGateFixture.bridge)
        let devices = gate.directory.appendingPathComponent("devices.json")
        let record = try #require(CompanionDeviceRegistry.load(from: devices).authenticate(token: "fixture-phone"))
        let grant = try #require(record.approvalRelay?.grant(for: record))
        #expect(fields["macDeviceId"] as? String == record.id)
        #expect(hash == CompanionDeviceRegistry.tokenHash(for: grant))
        #expect(!response.bodyString.contains(grant))
        #expect(!response.bodyString.contains(Self.push))
        let file = try String(contentsOf: devices, encoding: .utf8)
        #expect(!file.contains(grant) && !file.contains(proof) && !file.contains("fixture-gate"))
        let second = try server(gate, seed: false)
        #expect(await second.handleRequest(request(token: "other-phone")).bodyString == off)
        let status = await second.handleRequest(request())
        #expect(status.bodyString.contains(hash) && !status.bodyString.contains("deviceProof"))
        let renewed = await second.handleRequest(request(enable))
        #expect(renewed.statusCode == 200 && !renewed.bodyString.contains(hash))
        #expect(await second.handleRequest(request(off)).bodyString == off)
        #expect(await second.handleRequest(request(off)).bodyString == off)
        let third = try server(gate, seed: false)
        #expect(await third.handleRequest(request()).bodyString == off)
    }

    @Test func preparedWindowSendCannotOutliveTheOriginalPhoneLink() async throws {
        let gate = try await ApprovalGateFixture.make()
        defer { gate.cleanUp() }
        let link = try #require(await gate.relay.resolve(ApprovalGateFixture.bridge))
        let access = NativeWindowApprovalAccess()
        access.setLinkedDevices(["original"])
        let audience = access.audience()
        let send = try #require(await gate.relay.prepare(link))
        #expect(!send(Data(), "other", audience))
        access.setLinkedDevices([])
        access.setLinkedDevices(["original"])
        #expect(!send(Data(), "original", audience))
        #expect(await gate.capture.events.isEmpty)
        #expect(send(Data(), "original", access.audience()))
    }

    @Test func rechecksPinAndRejectsAnAmbiguousAddress() async throws {
        let gate = try await ApprovalGateFixture.make()
        defer { gate.cleanUp() }
        let link = try #require(await gate.relay.resolve(ApprovalGateFixture.bridge))
        let other = HostRecord(name: "Other", origin: gate.host.origin, hostId: gate.host.hostId)
        try await gate.store.upsert(other)
        #expect(await gate.relay.resolve(ApprovalGateFixture.bridge) == nil)
        await gate.capture.replacePin()
        let send = await gate.relay.prepare(link)
        #expect(send == nil)
        #expect(await gate.capture.events.isEmpty)
    }

    @Test(arguments: ["disable", "revoke", "stop", "rotate"])
    func delayedLookupCannotRestoreRetiredAccess(_ operation: String) async throws {
        let gate = try await ApprovalGateFixture.make()
        defer { gate.cleanUp() }
        let server = try server(gate)
        try await register(server)
        await gate.capture.pause()
        let pending = Task { await server.handleRequest(request(enable)) }
        defer { pending.cancel() }
        let deadline = ContinuousClock.now + .seconds(3)
        while await gate.capture.requests == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(await gate.capture.requests > 0)
        switch operation {
        case "revoke":
            let record = try #require(CompanionDeviceRegistry.load(
                from: gate.directory.appendingPathComponent("devices.json")
            ).authenticate(token: "fixture-phone"))
            #expect(await server.revokeDevice(id: record.id))
        case "stop": await server.stopListening()
        case "rotate":
            let body = #"{"token":"\#(String(repeating: "e8", count: 32))"}"#
            #expect(await server.handleRequest(request(body, path: "push-token")).statusCode == 200)
        default: #expect(await server.handleRequest(request(off)).bodyString == off)
        }
        await gate.capture.resume()
        #expect(await pending.value.statusCode == 409)
        let status = await server.handleRequest(request())
        #expect(status.statusCode == 401 || status.bodyString == off)
    }
}
