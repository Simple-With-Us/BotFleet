import CryptoKit
import Foundation

/// A phone selects a bridge by its advertised address.  The only network
/// destinations are independently enrolled owner gates in the Mac's store.
public struct NativeMacApprovalRelay: Sendable {
    struct Link: Codable, Equatable, Sendable {
        let recordID: String
        let hostID: String
        let gateOrigin: String
        let bridgeOrigin: String
        let credentialID: String?
        let nonce: UUID

        init?(host: HostRecord, bridgeOrigin: String) {
            guard !host.isLocal, let pin = host.hostId, pin.hasPrefix("server:"),
                  (try? host.validate()) != nil, host.origin.url.scheme == "https",
                  MacApprovalLink.canonicalBridgeOrigin(bridgeOrigin) == bridgeOrigin else { return nil }
            self.recordID = host.id
            self.hostID = pin
            self.gateOrigin = host.origin.url.absoluteString
            self.bridgeOrigin = bridgeOrigin
            self.credentialID = host.credentialID
            self.nonce = UUID()
        }

        func matches(_ host: HostRecord) -> Bool {
            !host.isLocal && host.id.utf8.elementsEqual(recordID.utf8)
                && host.hostId?.utf8.elementsEqual(hostID.utf8) == true && hostID.hasPrefix("server:")
                && host.origin.url.absoluteString.utf8.elementsEqual(gateOrigin.utf8) && host.origin.url.scheme == "https"
                && host.credentialID == credentialID
                && MacApprovalLink.canonicalBridgeOrigin(bridgeOrigin) == bridgeOrigin
        }

        /// A fresh nonce invalidates the previous grant on every opt-in.
        /// The phone receives only its digest and a proof for its current APNs registration.
        func grant(for device: CompanionDeviceRecord) -> String {
            let input = ["bf-mac-approval-link-v1", device.id, nonce.uuidString, recordID,
                         hostID, gateOrigin, bridgeOrigin].joined(separator: "\n")
            let key = SymmetricKey(data: Data(device.tokenHash.utf8))
            return HMAC<SHA256>.authenticationCode(for: Data(input.utf8), using: key)
                .map { String(format: "%02x", $0) }.joined()
        }

        func receipt(for device: CompanionDeviceRecord, token: String? = nil) -> CompanionHTTPResponse {
            let hash = CompanionDeviceRegistry.tokenHash(for: grant(for: device))
            struct Receipt: Encodable {
                let enabled = true
                let macDeviceId, grantHash, bridgeOrigin: String
                let deviceProof: String?
            }
            let proof = token.map { CompanionDeviceRegistry.tokenHash(for: "bf-relay-device-v1\n\(hash)\n\($0)") }
            return .json(200, Receipt(macDeviceId: device.id, grantHash: hash, bridgeOrigin: bridgeOrigin, deviceProof: proof))
        }
    }

    private final class NoRedirect: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    typealias Transport = @Sendable (URLRequest) async throws -> Data
    typealias Schedule = @Sendable (URLRequest) -> Void
    typealias SendApproval = @Sendable (Data, String, NativeWindowApprovalAccess.Audience?) -> Bool
    private let store: HostStore
    private let tokens: any HostTokenStore
    private let transport: Transport
    private let schedule: Schedule

    public init(store: HostStore) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 6
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        self.init(store: store, tokens: KeychainHostTokenStore(), schedule: { request in
            // Schedule synchronously while the original phone's gate is held.
            // The one-way POST does not retain a response body or retry.
            session.dataTask(with: request).resume()
        }) { request in
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url,
                  (200...299).contains(http.statusCode), data.count <= 65_536
            else { throw SavedHostError.invalidResponse }
            return data
        }
    }

    init(store: HostStore, tokens: any HostTokenStore, schedule: @escaping Schedule, transport: @escaping Transport) {
        self.store = store
        self.tokens = tokens
        self.transport = transport
        self.schedule = schedule
    }

    private func request(_ path: String, host: HostRecord, credential: HostGateCredential,
                         body: Data? = nil) throws -> URLRequest {
        var request = URLRequest(url: host.origin.url.appendingPathComponent(path),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        try credential.authorize(&request)
        return request
    }

    private func advertised(_ link: Link, host: HostRecord, credential: HostGateCredential) async throws -> Bool {
        struct Health: Decodable { let app: String; let ready: Bool; let hostId: String }
        struct Routes: Decodable { let endpoints: [CompanionEndpoint] }
        let health = try await transport(request("api/health", host: host, credential: credential))
        let identity = try JSONDecoder().decode(Health.self, from: health)
        guard identity.app == "botfleet", identity.ready, identity.hostId == link.hostID else { return false }
        let routes = try await transport(request("api/companion/bridge/endpoints", host: host, credential: credential))
        return try JSONDecoder().decode(Routes.self, from: routes).endpoints.contains {
            $0.isSecure && MacApprovalLink.canonicalBridgeOrigin($0.url) == link.bridgeOrigin
        }
    }

    func resolve(_ bridgeOrigin: String) async -> Link? {
        guard let hosts = try? await store.hosts() else { return nil }
        var result: Link?
        for host in hosts {
            guard !Task.isCancelled else { return nil }
            guard let link = Link(host: host, bridgeOrigin: bridgeOrigin),
                  let credential = try? tokens.read(for: host),
                  (try? await advertised(link, host: host, credential: credential)) == true else { continue }
            guard result == nil else { return nil }
            result = link
        }
        guard let result, await saved(result) != nil else { return nil }
        return result
    }

    func saved(_ link: Link, observing authorization: NativeApprovalAuthorization? = nil) async -> HostRecord? {
        if let authorization {
            return try? await store.observeApprovalBinding(matching: link.matches, authorization: authorization)
        }
        return try? await store.hosts().first(where: link.matches)
    }

    /// Perform the network checks before the server's final local revocation,
    /// request and SSE checks.  The returned operation has no further discovery.
    func prepare(_ link: Link) async -> SendApproval? {
        guard let host = await saved(link), let credential = try? tokens.read(for: host),
              (try? await advertised(link, host: host, credential: credential)) == true,
              await saved(link) == host, !Task.isCancelled else { return nil }
        return { body, deviceID, audience in
            guard !Task.isCancelled,
                  let delivery = try? request("api/companion/bridge/mac-approval", host: host,
                                              credential: credential, body: body) else { return false }
            // Never log a grant, card or response.  The original request remains
            // available on the Mac and via the authenticated companion.
            if let audience {
                return audience.deliver(to: deviceID) { schedule(delivery) }
            }
            schedule(delivery)
            return true
        }
    }
}
