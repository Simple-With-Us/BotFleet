import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(Network)
import Network
#endif

/// Linearizes a paired display-metadata commit with persisted device revocation.
final class NativeBotProfileAuthorization: @unchecked Sendable {
    struct Revoked: Error {}
    private let lock = NSLock()
    private var revoked = false

    func perform<T>(_ action: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        guard !revoked else { throw Revoked() }
        return try action()
    }

    func revoke(ifPersisted persist: () -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard persist() else { return false }
        revoked = true
        return true
    }

    func invalidate() {
        lock.withLock { revoked = true }
    }
}

/// Represents an incoming HTTP request to the native companion server.
/// Used both by the `NWListener` wire parser and by direct unit tests.
public struct CompanionHTTPRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public let queryItems: [String: String]
    public let headers: [String: String]
    public let body: Data?
    public let remoteAddress: String

    public init(
        method: String,
        path: String,
        queryItems: [String: String] = [:],
        headers: [String: String] = [:],
        body: Data? = nil,
        remoteAddress: String = "127.0.0.1"
    ) {
        self.method = method.uppercased()
        let (cleanPath, parsedQuery) = Self.splitPathAndQuery(path)
        self.path = cleanPath
        var mergedQuery = parsedQuery
        for (k, v) in queryItems {
            mergedQuery[k] = v
        }
        self.queryItems = mergedQuery
        self.headers = headers
        self.body = body
        self.remoteAddress = remoteAddress
    }

    public init(
        method: String,
        path: String,
        queryItems: [String: String] = [:],
        headers: [String: String] = [:],
        jsonString: String,
        remoteAddress: String = "127.0.0.1"
    ) {
        var updatedHeaders = headers
        if !updatedHeaders.keys.contains(where: { $0.lowercased() == "content-type" }) {
            updatedHeaders["Content-Type"] = "application/json"
        }
        self.init(
            method: method,
            path: path,
            queryItems: queryItems,
            headers: updatedHeaders,
            body: Data(jsonString.utf8),
            remoteAddress: remoteAddress
        )
    }

    public func headerValue(for name: String) -> String? {
        let lower = name.lowercased()
        return headers.first(where: { $0.key.lowercased() == lower })?.value
    }

    private static func splitPathAndQuery(_ rawPath: String) -> (String, [String: String]) {
        guard let questionIndex = rawPath.firstIndex(of: "?") else {
            return (rawPath, [:])
        }
        let cleanPath = String(rawPath[..<questionIndex])
        let queryString = String(rawPath[rawPath.index(after: questionIndex)...])
        var items: [String: String] = [:]
        var components = URLComponents()
        components.percentEncodedQuery = queryString
        for item in components.queryItems ?? [] {
            items[item.name] = item.value ?? ""
        }
        return (cleanPath, items)
    }
}

/// Represents an HTTP response returned by `NativeCompanionServer`.
public struct CompanionHTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data
    fileprivate var windowAuthorization: NativeApprovalAuthorization?

    public init(
        statusCode: Int,
        headers: [String: String] = NativeCompanionServer.defaultJSONResponseHeaders,
        body: Data
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.statusCode == rhs.statusCode && lhs.headers == rhs.headers && lhs.body == rhs.body
    }

    fileprivate func requiringWindowAuthorization(_ authorization: NativeApprovalAuthorization?) -> Self {
        var response = self
        response.windowAuthorization = authorization
        return response
    }

    public var bodyString: String {
        String(data: body, encoding: .utf8) ?? ""
    }

    public func decodeJSON<T: Decodable>(_ type: T.Type, decoder: JSONDecoder = JSONDecoder()) throws -> T {
        try decoder.decode(type, from: body)
    }

    public static func json<T: Encodable>(_ statusCode: Int, _ payload: T, encoder: JSONEncoder = JSONEncoder()) -> CompanionHTTPResponse {
        let data = (try? encoder.encode(payload)) ?? Data("{}".utf8)
        return CompanionHTTPResponse(statusCode: statusCode, body: data)
    }

    public static func error(_ statusCode: Int, _ message: String) -> CompanionHTTPResponse {
        json(statusCode, ["error": message])
    }
}

/// Runtime configuration exposed and updated through `NativeCompanionServer`.
public struct CompanionServerConfig: Codable, Sendable, Equatable {
    public var allowRemoteDesktopLaunch: Bool
    public var autoUpdateEnabled: Bool
    public var roomTerminology: String
    public var dataDirectory: String?

    public init(
        allowRemoteDesktopLaunch: Bool = false,
        autoUpdateEnabled: Bool = true,
        roomTerminology: String = "Room",
        dataDirectory: String? = nil
    ) {
        self.allowRemoteDesktopLaunch = allowRemoteDesktopLaunch
        self.autoUpdateEnabled = autoUpdateEnabled
        self.roomTerminology = roomTerminology
        self.dataDirectory = dataDirectory
    }
}

/// How phones can reach this computer, as the app knows it.  The companion
/// server answers `GET /api/companion/endpoints` and the pairing response
/// from this value only, never from a request's `Host` or `X-Forwarded-*`
/// headers, which whoever sent the request controls.  The empty default
/// advertises nothing, and the phone keeps the routes it already has.
public struct CompanionEndpointAdvertisement: Sendable, Equatable {
    /// What the phone calls this computer in its connection list.
    public var serverName: String
    /// Legacy host names, best first, for phone builds that predate typed
    /// endpoints.  Sent only with the pairing response, as
    /// `companion/src/proxy.ts` does.
    public var hosts: [String]
    /// Complete routes, each with its own scheme and port.
    public var endpoints: [CompanionEndpoint]
    /// True when these are the server's routes, read from its companion
    /// bridge, and not this computer's own. It is a mark for the app that
    /// shows the advertisement: a pairing invite built from it is a bridge
    /// invite, which a phone holds beside its Mac pairing instead of in its
    /// place (`PairingInvite.role`). It is never sent on the wire from here;
    /// this computer is never the bridge.
    public var isBridge: Bool

    public init(
        serverName: String = "",
        hosts: [String] = [],
        endpoints: [CompanionEndpoint] = [],
        isBridge: Bool = false
    ) {
        self.serverName = serverName
        self.hosts = hosts
        self.endpoints = endpoints
        self.isBridge = isBridge
    }

    /// Builds an ordered endpoint advertisement from explicit host inputs,
    /// matching `companionEndpointCandidates` in `companion/src/endpoints.ts`.
    /// LAN routes are included only when `allowCleartextLAN` is enabled.
    public static func build(
        serverName: String,
        port: UInt16,
        hostedURL: String? = nil,
        tailnetHost: String? = nil,
        lanHosts: [String] = [],
        allowCleartextLAN: Bool = false
    ) -> CompanionEndpointAdvertisement {
        var endpoints: [CompanionEndpoint] = []
        var hosts: [String] = []
        var seenHosts = Set<String>()

        if let hostedURL {
            let trimmed = hostedURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if let endpoint = CompanionEndpoint(url: trimmed, kind: .hosted, priority: 0) {
                endpoints.append(endpoint)
            }
        }

        if port > 0, let tailnetHost, let cleaned = cleanCandidateHost(tailnetHost) {
            if let endpoint = CompanionEndpoint.direct(
                host: cleaned,
                port: Int(port),
                kind: .tailnet,
                priority: 100
            ) {
                endpoints.append(endpoint)
                if seenHosts.insert(cleaned).inserted {
                    hosts.append(cleaned)
                }
            }
        }

        if allowCleartextLAN, port > 0 {
            for (index, rawHost) in lanHosts.enumerated() {
                guard let cleaned = cleanCandidateHost(rawHost) else { continue }
                let inferred = CompanionEndpoint.inferredDirectKind(cleaned)
                let directKind: CompanionEndpointKind = inferred == .bonjour ? .bonjour : .lan
                if let endpoint = CompanionEndpoint.direct(
                    host: cleaned,
                    port: Int(port),
                    kind: directKind,
                    priority: 200 + index
                ) {
                    endpoints.append(endpoint)
                    if seenHosts.insert(cleaned).inserted {
                        hosts.append(cleaned)
                    }
                }
            }
        }

        return NativeCompanionServer.sanitizedAdvertisement(
            CompanionEndpointAdvertisement(serverName: serverName, hosts: hosts, endpoints: endpoints)
        )
    }

    private static func isValidIPv6Literal(_ candidate: String) -> String? {
        var bare = candidate
        if bare.hasPrefix("["), bare.hasSuffix("]"), bare.count > 2 {
            bare = String(bare.dropFirst().dropLast())
        }
        guard !bare.isEmpty, bare.contains(":") else { return nil }
        var addr = in6_addr()
        guard bare.withCString({ inet_pton(AF_INET6, $0, &addr) == 1 }) else {
            return nil
        }
        return bare
    }

    private static func cleanCandidateHost(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= 253,
              !trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            return nil
        }
        if let ipv6 = isValidIPv6Literal(trimmed) {
            return ipv6
        }
        guard !trimmed.contains(where: { $0.isWhitespace || "/?#:@[]".contains($0) }) else {
            return nil
        }
        return trimmed
    }
}

/// Bot summary returned on `GET /api/bots` and `GET /api/fleet`.
public struct CompanionBotRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public var name: String
    public var title: String
    public var status: String

    public init(id: String, name: String, title: String, status: String = "idle") {
        self.id = id
        self.name = name
        self.title = title
        self.status = status
    }
}

/// Search item returned by `GET /api/search`.
public struct CompanionSearchItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let threadId: String
    public let snippet: String
    public let content: String
    public let createdAt: Double

    public init(from result: DatabaseSearchResult) {
        self.id = result.id
        self.threadId = result.threadId
        self.snippet = result.snippet
        self.content = result.content
        self.createdAt = result.createdAt
    }
}

/// Search response envelope for `GET /api/search`.
public struct CompanionSearchResponse: Codable, Sendable, Equatable {
    public let results: [CompanionSearchItem]
    public let hits: [SearchHit]?
}

// MARK: - Native APNs ES256 Provider

/// Errors thrown by `NativeAPNsProvider` when signing tokens or building push requests.
public enum NativeAPNsError: LocalizedError, Sendable, Equatable {
    case invalidPrivateKey(String)
    case invalidDeviceToken
    case malformedJWT
    case signatureVerificationFailed

    public var errorDescription: String? {
        switch self {
        case .invalidPrivateKey(let detail):
            return "Invalid APNs P-256 private key: \(detail)"
        case .invalidDeviceToken:
            return "Device token must be a non-empty hex string."
        case .malformedJWT:
            return "JWT does not contain three base64url segments."
        case .signatureVerificationFailed:
            return "ES256 JWT signature verification failed."
        }
    }
}

/// Pure-Swift APNs provider using CryptoKit `P256.Signing.PrivateKey` (`ES256`) JWT authentication.
/// Eliminates the Node sidecar `apns.ts` child process while sharing `PushSenderHealth` telemetry.
public actor NativeAPNsProvider {
    public let keyId: String
    public let teamId: String
    public let bundleId: String
    public let production: Bool

    private let signingMaterial: P256.Signing.PrivateKey
    private var cachedToken: (jwt: String, issuedAt: Date)?
    /// Reuse provider JWTs for 50 minutes (Apple enforces a 20-minute minimum refresh interval and 60-minute expiry).
    public static let tokenReuseInterval: TimeInterval = 50 * 60

    private var sentCount: Int = 0
    private var failedCount: Int = 0
    private var droppedCount: Int = 0
    private var lastSentAtMs: Double?
    private var lastErrorAtMs: Double?
    private var lastError: String?
    private var keyRejected: String?

    public init(
        p8PEM: String,
        keyId: String,
        teamId: String,
        bundleId: String = "app.botfleet.ios",
        production: Bool = true
    ) throws {
        do {
            self.signingMaterial = try P256.Signing.PrivateKey(pemRepresentation: p8PEM)
        } catch {
            throw NativeAPNsError.invalidPrivateKey(error.localizedDescription)
        }
        self.keyId = keyId
        self.teamId = teamId
        self.bundleId = bundleId
        self.production = production
    }

    public init(
        signingMaterial: P256.Signing.PrivateKey,
        keyId: String,
        teamId: String,
        bundleId: String = "app.botfleet.ios",
        production: Bool = true
    ) {
        self.signingMaterial = signingMaterial
        self.keyId = keyId
        self.teamId = teamId
        self.bundleId = bundleId
        self.production = production
    }

    public nonisolated var publicKey: P256.Signing.PublicKey {
        signingMaterial.publicKey
    }

    /// Generates or returns a cached ES256 JWT signed with the provider's `.p8` key.
    public func providerToken(now: Date = Date(), forceRefresh: Bool = false) throws -> String {
        if !forceRefresh,
           let cached = cachedToken,
           now.timeIntervalSince(cached.issuedAt) < Self.tokenReuseInterval,
           now.timeIntervalSince(cached.issuedAt) >= 0 {
            return cached.jwt
        }

        let jwt = try Self.generateES256JWT(
            signingMaterial: signingMaterial,
            keyId: keyId,
            teamId: teamId,
            issuedAt: now
        )
        cachedToken = (jwt, now)
        return jwt
    }

    /// Stateless helper that signs an APNs ES256 JWT using CryptoKit P-256.
    public static func generateES256JWT(
        signingMaterial: P256.Signing.PrivateKey,
        keyId: String,
        teamId: String,
        issuedAt: Date = Date()
    ) throws -> String {
        let iat = Int(issuedAt.timeIntervalSince1970.rounded(.down))
        let headerJSON = "{\"alg\":\"ES256\",\"kid\":\"\(keyId)\"}"
        let claimsJSON = "{\"iss\":\"\(teamId)\",\"iat\":\(iat)}"

        let headerB64 = base64URLEncode(Data(headerJSON.utf8))
        let claimsB64 = base64URLEncode(Data(claimsJSON.utf8))
        let signingInput = "\(headerB64).\(claimsB64)"

        let signature = try signingMaterial.signature(for: Data(signingInput.utf8))
        // JWS ES256 requires the 64-byte IEEE P1363 raw (r || s) representation.
        let signatureB64 = base64URLEncode(signature.rawRepresentation)
        return "\(signingInput).\(signatureB64)"
    }

    /// Verifies an ES256 JWT against a `P256.Signing.PublicKey` and returns the decoded header and claims dictionaries.
    public static func verifyES256JWT(
        _ jwt: String,
        publicKey: P256.Signing.PublicKey
    ) throws -> (header: [String: Any], claims: [String: Any]) {
        let parts = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else {
            throw NativeAPNsError.malformedJWT
        }
        let headerB64 = String(parts[0])
        let claimsB64 = String(parts[1])
        let signatureB64 = String(parts[2])

        guard let headerData = base64URLDecode(headerB64),
              let claimsData = base64URLDecode(claimsB64),
              let sigData = base64URLDecode(signatureB64) else {
            throw NativeAPNsError.malformedJWT
        }

        let signingInput = Data("\(headerB64).\(claimsB64)".utf8)
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: sigData)
        guard publicKey.isValidSignature(signature, for: signingInput) else {
            throw NativeAPNsError.signatureVerificationFailed
        }

        guard let headerObj = try JSONSerialization.jsonObject(with: headerData) as? [String: Any],
              let claimsObj = try JSONSerialization.jsonObject(with: claimsData) as? [String: Any] else {
            throw NativeAPNsError.malformedJWT
        }
        return (headerObj, claimsObj)
    }

    /// Builds an authenticated HTTP/2 APNs push `URLRequest`.
    public func buildPushRequest(
        deviceToken: String,
        payload: [String: Any],
        pushType: String = "alert",
        priority: Int = 10,
        topic: String? = nil,
        now: Date = Date()
    ) throws -> URLRequest {
        let trimmedToken = deviceToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty,
              trimmedToken.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) }) else {
            throw NativeAPNsError.invalidDeviceToken
        }

        let jwt = try providerToken(now: now)
        let host = production ? "api.push.apple.com" : "api.sandbox.push.apple.com"
        guard let url = URL(string: "https://\(host)/3/device/\(trimmedToken)") else {
            throw NativeAPNsError.invalidDeviceToken
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("bearer \(jwt)", forHTTPHeaderField: "authorization")
        request.setValue(topic ?? bundleId, forHTTPHeaderField: "apns-topic")
        request.setValue(pushType, forHTTPHeaderField: "apns-push-type")
        request.setValue(String(priority), forHTTPHeaderField: "apns-priority")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        return request
    }

    public func recordSendSuccess(at now: Date = Date()) {
        sentCount += 1
        lastSentAtMs = now.timeIntervalSince1970 * 1000.0
    }

    public func recordSendFailure(reason: String, isKeyRejected: Bool = false, at now: Date = Date()) {
        failedCount += 1
        lastErrorAtMs = now.timeIntervalSince1970 * 1000.0
        lastError = reason
        if isKeyRejected {
            keyRejected = reason
        }
    }

    public var isKeyRejected: Bool {
        keyRejected != nil
    }

    public func healthSnapshot(tokensRegistered: Int) -> PushSenderHealth {
        PushSenderHealth(
            configured: true,
            production: production,
            tokensRegistered: tokensRegistered,
            sent: sentCount,
            failed: failedCount,
            lastSentAt: lastSentAtMs,
            lastErrorAt: lastErrorAtMs,
            lastError: lastError,
            keyRejected: keyRejected,
            dropped: droppedCount
        )
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func base64URLDecode(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }
}

// MARK: - NativeCompanionServer Actor

/// Errors thrown by `NativeCompanionServer` itself (not by the routes it serves).
public enum NativeCompanionServerError: LocalizedError, Sendable, Equatable {
    case invalidPort(UInt16)

    public var errorDescription: String? {
        switch self {
        case .invalidPort(let port):
            return "Invalid companion server port \(port)."
        }
    }
}

/// Upper bounds, in UTF-8 bytes, on the fields a paired device can send.
/// Every request body field is bounded before it can reach SQLite or the FTS
/// index, so a single request cannot exhaust memory or a downstream buffer.
public enum CompanionFieldLimits {
    public static let pairingCode = 128
    public static let searchQuery = 512
    public static let searchThreadId = 128
    public static let messageId = 128
    public static let messageRole = 64
    public static let messageKind = 64
    public static let messageContent = 64 * 1024
    public static let messageTitle = 512
    public static let pushToken = 512
    public static let roomTerminology = 256
    public static let waitPrompt = 4_000
    public static let waitIdentifier = 256
    public static let waitThreadId = 256
    public static let waitBotId = 256
    public static let waitPath = 1_024
}

private struct NativeWaitPredicatePayload: Decodable {
    let kind: String
    let relativePath: String?
    let pid: Int32?
    let startTime: Double?
}

private struct NativeWaitCreatePayload: Decodable {
    let botId: String
    let threadId: String
    let prompt: String
    let predicate: NativeWaitPredicatePayload
    let timeoutSeconds: Double?
}

/// Snapshot of an open pairing window for desktop UI display and verification.
/// Never written to disk.
public struct NativePairingWindow: Equatable, Sendable {
    public let code: String
    public let qrCredential: String?
    public let expiresAt: Date
    public let attemptsRemaining: Int

    public init(code: String, qrCredential: String?, expiresAt: Date, attemptsRemaining: Int) {
        self.code = code
        self.qrCredential = qrCredential
        self.expiresAt = expiresAt
        self.attemptsRemaining = attemptsRemaining
    }
}

private struct SSEHelloPayload: Encodable {
    let kind: String
    let cursor: String
    let resumed: Bool
}

private struct SSEMessageItemPayload: Encodable {
    let id: String
    let role: String
    let kind: String
    let at: Double
    let text: String
}

private struct SSEMessageFramePayload: Encodable {
    let kind: String
    let seq: Int
    let threadId: String
    let message: SSEMessageItemPayload
}

private struct SSEThreadInterruptedPayload: Encodable {
    let kind: String
    let seq: Int
    let threadId: String
}

private struct NativeChatFramePayload<Payload: Encodable>: Encodable {
    let kind: String
    let seq: Int
    let threadId: String?
    let key: String
    let payload: Payload

    private struct Key: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(kind, forKey: Key(stringValue: "kind"))
        try container.encode(seq, forKey: Key(stringValue: "seq"))
        try container.encodeIfPresent(threadId, forKey: Key(stringValue: "threadId"))
        try container.encode(payload, forKey: Key(stringValue: key))
    }
}

private struct SSENotifyFramePayload: Encodable {
    let kind: String
    let seq: Int
    let notification: NotificationFrame
}

/// Pure-Swift HTTP and SSE companion server actor built on `Network.framework`.
/// Enforces the default-deny allowlist from `companion/src/routes.ts`, constant-time
/// Bearer token verification, and both BF-2489 security gates on `POST /api/desktop/open`.
public actor NativeCompanionServer {
    public typealias APNsTransport = @Sendable (URLRequest) async throws -> (statusCode: Int, body: Data)

    private let database: DatabaseService
    private var nativeChat: NativeCompanionChat?
    private var nativeChatObserver: Task<Void, Never>?
    // A revocation and an in-flight answer must be ordered at the broker's
    // claim, even when either actor suspended after checking its own state.
    private var approvalAuthorizations: [String: NativeApprovalAuthorization] = [:]
    private var latestApprovalSnapshot: (messages: [Data: [Message]], revision: UInt64)?
    private var approvalDeliveryGeneration: UInt64 = 0
    private var nativeChatDeltaTails: [Data: [String: String]] = [:]
    private static let nativeChatDeltaTailLength = 256
    /// The injecting app composition owns this shared runtime; listener activation does not transfer lifetime ownership.
    private let nativeRuntime: NativeRuntimeServices?
    /// Only the native Mac app supplies an opened host for paired turns.
    private let pairedChatHost: NativeMacRuntimeHost.Opened?
    /// The paired fleet, held only as token digests and per-device push tokens.
    /// When `deviceStoreURL` is set the fleet is durable across restarts, as
    /// `companion/src/devices.ts` keeps it; without one it is memory-only,
    /// which is what direct unit tests get.
    private var deviceRegistry: CompanionDeviceRegistry
    private var profileAuthorizations: [String: NativeBotProfileAuthorization] = [:]
    private let deviceStoreURL: URL?
    /// When `lastSeenAt` last reached disk (ms), and whether fresher
    /// sightings are waiting.  Sightings from every device share one
    /// flush window, so a burst of authenticated requests across the
    /// fleet rewrites `devices.json` at most once per
    /// `lastSeenWriteIntervalMs` instead of once per device.
    private var lastSeenPersistedAtMs: Double?
    private var lastSeenPersistPending = false
    /// The six-digit code a person types on the phone.
    private var pairingCode: String?
    /// The high-entropy credential the Mac puts in its pairing QR code.  It
    /// redeems the same window as `pairingCode`, and the two share one
    /// wrong-guess budget, as in `companion/src/devices.ts` (`PairingWindow`).
    private var pairingQRCredential: String?
    /// When the open pairing window closes.  `nil` means no window is open.
    private var pairingCodeExpiresAt: Date?
    /// How many more wrong pairing credentials the open window will accept,
    /// counting both variants together.
    private var pairingAttemptsRemaining: Int = 0
    /// The last successful redemption that named a `pairRequestId`, kept
    /// until the window's original expiry so the same phone request can
    /// recover a reply lost in transit.
    private var pairingReplay: PairingReplay?
    private var endpointAdvertisement: CompanionEndpointAdvertisement
    /// The placement the Mac app last applied, when it has told this server.
    /// A phone reads it to learn which side owns the work: under
    /// `serverFirst` a phone that is also paired with the server's bridge
    /// follows the bridge first. It is the app's to set (`setPlacement`) and
    /// outlives a socket stop, unlike the routes.
    private var appliedPlacement: NativePlacementMode?
    private let clock: @Sendable () -> Date
    private var config: CompanionServerConfig
    private var bots: [CompanionBotRecord]
    private var apnsProvider: NativeAPNsProvider?
    private let approvalRelay: NativeMacApprovalRelay?
    private let windowApprovalAccess = NativeWindowApprovalAccess()
    private var linkingApprovals: [String: UUID] = [:]
    private let apnsTransport: APNsTransport
    private var interruptedThreadIds: Set<String> = []
    private let streamId: String = String(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12))
    private var lastEventSeq: Int = 0
    private var sseReplayBuffer: [SSEFrame] = []

    struct SSEFrame: Sendable {
        let seq: Int
        fileprivate let value: String
        fileprivate var window: (audience: NativeWindowApprovalAccess.Audience, noop: String)?

        /// Schedule the write while the captured audience still permits it.
        func deliver(to deviceID: String?, _ write: (String) -> Void) {
            guard let window else { write(value); return }
            if let deviceID, window.audience.deliver(to: deviceID, { write(value) }) { return }
            write(window.noop)
        }

        fileprivate func rendered(to deviceID: String?) -> String {
            var rendered = ""
            deliver(to: deviceID) { rendered = $0 }
            return rendered
        }
    }

    /// The device identity lets revocation finish just that pairing's streams.
    private struct SSESubscriber {
        let deviceId: String?
        let yield: (SSEFrame) -> Void
        let finish: () -> Void
    }
    private var sseContinuationById: [UUID: SSESubscriber] = [:]

    public private(set) var desktopOpenCount: Int = 0
    public private(set) var shutdownRequested: Bool = false
    public private(set) var stoppedMarkerPath: String?

    /// Cache-control and CDN headers matching `PRIVATE_RESPONSE_HEADERS` in
    /// `companion/src/proxy.ts` so companion payloads never enter shared caches.
    public static let privateResponseHeaders: [String: String] = [
        "Cache-Control": "private, no-store",
        "CDN-Cache-Control": "no-store",
        "Cloudflare-CDN-Cache-Control": "no-store",
        "Pragma": "no-cache",
        "Vary": "Authorization",
    ]

    public static let defaultJSONResponseHeaders: [String: String] = {
        var merged = privateResponseHeaders
        merged["Content-Type"] = "application/json; charset=utf-8"
        return merged
    }()

    /// A pairing window lives for two minutes and tolerates five wrong guesses
    /// before it burns, matching `companion/src/devices.ts`
    /// (`PAIRING_TTL_MS`, `MAX_PAIRING_ATTEMPTS`).
    public static let pairingWindowTTL: TimeInterval = 120
    public static let pairingMaxAttempts: Int = 5

    /// The identity `GET /api/health` reports.  The phone probes health
    /// before it sends a pairing credential and refuses any server that does
    /// not name itself this way (`CompanionClient.healthy`).
    public static let healthAppIdentity: String = "botfleet"

    /// The most endpoints or hosts one answer carries, and the longest server
    /// name, matching `companion/src/endpoints.ts` (`MAX_COMPANION_ENDPOINTS`)
    /// and `companion/src/proxy.ts` (`endpointSnapshot`).
    public static let maxAdvertisedEndpoints: Int = 8
    public static let maxAdvertisedServerNameLength: Int = 200
    public static let maxAdvertisedEndpointPriority: Int = 10_000

    /// The default and the maximum number of rows one search may return.  The
    /// limit is clamped before it reaches `sqlite3_bind_int`, which takes an
    /// `Int32`: an oversized value would trap, and a negative value would
    /// become `LIMIT -1` (no limit at all).
    public static let defaultSearchLimit: Int = 50
    public static let maxSearchLimit: Int = 500

    /// The largest request the server buffers, in bytes.  A request is
    /// buffered before it is routed or authenticated, so an unauthenticated
    /// peer must not be able to grow the process's memory.
    public static let maxRequestBytes: Int = 256 * 1024

    /// How many SSE frames are kept for a subscriber that is not reading, and
    /// how many recent frames are kept for `<streamId>:<seq>` reconnect replay.
    public static let sseBufferCapacity: Int = 256
    public static let sseReplayBufferCapacity: Int = 256

    /// The address returned for a peer whose endpoint kind this server does not
    /// recognise.  It is deliberately not a loopback address: an unclassified
    /// peer must fail the loopback gate closed, not open.
    public static let unclassifiedRemoteAddress: String = "0.0.0.0"

    /// The action `POST /api/desktop/open` runs once both BF-2489 gates
    /// pass.  Nil leaves the route answering `501`.
    private var onDesktopOpen: (@Sendable () async throws -> Void)?
    private var onShutdown: (@Sendable () async -> Void)?
    private let installedMacBuild: MacInstalledBuild?
    // A replacement may be reserved while the previous listener still owns
    // the socket. Requests are scoped to the installed listener.
    private(set) var activeListenerGeneration: UInt64?
    private var fileListenerAuthorization = NativeApprovalAuthorization()

    #if canImport(Network)
    private var listener: NWListener?
    private var listenerGeneration: UInt64 = 0
    private var listenerUpdateSequence: UInt64 = 0
    private let listenerQueue = DispatchQueue(label: "app.botfleet.companion-server", qos: .userInitiated)
    #endif

    /// `endpointAdvertisement` is what the app knows about its own routes;
    /// the empty default advertises none.  `clock` is the time every pairing
    /// window and replay is measured against; tests pass a manual one.
    ///
    /// `pairedTokens` are raw bearer tokens the caller already holds; each
    /// becomes a device record kept only as its digest.  `deviceStoreURL`
    /// is the durable `devices.json`: the fleet is loaded from it here and
    /// written back on every pairing change, so a paired phone survives a
    /// restart of the listener.
    public init(
        database: DatabaseService,
        pairedTokens: Set<String> = [],
        deviceStoreURL: URL? = nil,
        pairingCode: String? = nil,
        pairingQRCredential: String? = nil,
        config: CompanionServerConfig = CompanionServerConfig(),
        bots: [CompanionBotRecord] = [],
        apnsProvider: NativeAPNsProvider? = nil,
        apnsTransport: APNsTransport? = nil,
        approvalRelay: NativeMacApprovalRelay? = nil,
        nativeRuntime: NativeRuntimeServices? = nil,
        pairedChatHost: NativeMacRuntimeHost.Opened? = nil,
        endpointAdvertisement: CompanionEndpointAdvertisement = CompanionEndpointAdvertisement(),
        onDesktopOpen: (@Sendable () async throws -> Void)? = nil,
        onShutdown: (@Sendable () async -> Void)? = nil,
        installedMacBuild: MacInstalledBuild? = nil,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.database = database
        self.deviceStoreURL = deviceStoreURL
        var registry = deviceStoreURL.map { CompanionDeviceRegistry.load(from: $0) }
            ?? CompanionDeviceRegistry()
        let seededAtMs = clock().timeIntervalSince1970 * 1000
        for token in pairedTokens.sorted()
        where !token.isEmpty && !registry.contains(token: token)
            && registry.count < CompanionDeviceRegistry.maxDevices {
            registry.register(name: "Companion", token: token, nowMs: seededAtMs)
        }
        self.deviceRegistry = registry
        self.pairingCode = pairingCode
        self.pairingQRCredential = pairingQRCredential
        let opensWindow = pairingCode != nil || pairingQRCredential != nil
        self.pairingCodeExpiresAt = opensWindow
            ? clock().addingTimeInterval(NativeCompanionServer.pairingWindowTTL)
            : nil
        self.pairingAttemptsRemaining = opensWindow ? NativeCompanionServer.pairingMaxAttempts : 0
        self.endpointAdvertisement = NativeCompanionServer.sanitizedAdvertisement(endpointAdvertisement)
        self.clock = clock
        self.config = config
        self.bots = bots
        self.apnsProvider = apnsProvider
        self.approvalRelay = approvalRelay
        self.apnsTransport = apnsTransport ?? { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (status, data)
        }
        self.nativeRuntime = nativeRuntime
        self.pairedChatHost = pairedChatHost
        self.onDesktopOpen = onDesktopOpen
        self.onShutdown = onShutdown
        self.installedMacBuild = installedMacBuild
    }

    /// Dormant unless a composition explicitly supplies the paired turn broker.
    static func withPairedChat(
        database: DatabaseService, pairingCode: String? = nil, nativeChat: NativeCompanionChat
    ) async -> NativeCompanionServer {
        let server = NativeCompanionServer(database: database, pairingCode: pairingCode)
        _ = await server.bindPairedChat(nativeChat, for: database)
        return server
    }

    func bindPairedChat(_ broker: NativeCompanionChat, for database: DatabaseService) async -> Bool {
        guard self.database === database else { return false }
        if let nativeChat { return nativeChat === broker }
        let events = await broker.events()
        // A competing attach could have won while observer registration suspended.
        if let nativeChat { return nativeChat === broker }
        nativeChat = broker
        await broker.setWindowApprovalAccess(windowApprovalAccess)
        nativeChatObserver = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { return }
                await self?.broadcastNativeChatEvent(event)
            }
        }
        return true
    }

    deinit {
        windowApprovalAccess.setLinkedDevices([])
        nativeChatObserver?.cancel()
    }

    // MARK: - Security Helpers

    /// Constant-time comparison of two secret strings so timing attacks cannot leak token prefixes.
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        let maxCount = max(lhsBytes.count, rhsBytes.count)
        var diff: UInt8 = lhsBytes.count == rhsBytes.count ? 0 : 1
        for i in 0..<maxCount {
            let a = i < lhsBytes.count ? lhsBytes[i] : 0
            let b = i < rhsBytes.count ? rhsBytes[i] : 0
            diff |= (a ^ b)
        }
        return diff == 0
    }

    /// Loopback address classifier for BF-2489 and system shutdown routes.
    /// Accepts `127.0.0.1`, `::1`, and `::ffff:127.0.0.1` (with or without bracketed IPv6 notation).
    public static func isLoopbackAddress(_ rawAddress: String) -> Bool {
        var cleaned = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleaned.hasPrefix("[") && cleaned.hasSuffix("]") {
            cleaned.removeFirst()
            cleaned.removeLast()
        } else if cleaned.hasPrefix("["), let closeBracket = cleaned.firstIndex(of: "]") {
            cleaned = String(cleaned[cleaned.index(after: cleaned.startIndex)..<closeBracket])
        } else if cleaned.filter({ $0 == ":" }).count == 1, let colon = cleaned.lastIndex(of: ":") {
            // Strip port from IPv4 `127.0.0.1:54321`
            cleaned = String(cleaned[..<colon])
        }
        return cleaned == "127.0.0.1" || cleaned == "::1" || cleaned == "::ffff:127.0.0.1"
    }

    /// True when `presented` is the non-empty `expected` credential, compared
    /// in constant time.
    static func matchesPairingCredential(_ presented: String, _ expected: String?) -> Bool {
        guard let expected, !expected.isEmpty else { return false }
        return constantTimeEquals(presented, expected)
    }

    /// The SHA-256 of a pairing credential, in hex.  A replay is matched on
    /// this digest, so the raw credential is not kept once it is spent.
    static func pairingCredentialDigest(_ credential: String) -> String {
        SHA256.hash(data: Data(credential.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The pairing idempotency key, or `nil`.  The shape matches
    /// `companion/src/devices.ts` (`^[A-Za-z0-9._-]{16,128}$`); anything else
    /// counts as absent, so that request is redeemed exactly once.
    static func validPairRequestId(_ raw: String?) -> String? {
        guard let raw,
              (16...128).contains(raw.utf8.count),
              raw.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                      $0 == 45 || $0 == 46 || $0 == 95
              })
        else { return nil }
        return raw
    }

    /// A device name is untrusted display text from the phone.  Control
    /// characters become spaces and the result is trimmed and clamped, as in
    /// `companion/src/devices.ts` (`cleanDeviceName`).
    static func cleanDeviceName(_ raw: String?) -> String {
        let space: Unicode.Scalar = " "
        var scalars = String.UnicodeScalarView()
        for scalar in (raw ?? "").unicodeScalars {
            let value = scalar.value
            let isControl = value < 0x20 || (0x7F...0x9F).contains(value) || value == 0x2028 || value == 0x2029 ||
                (0x202A...0x202E).contains(value) || (0x2066...0x2069).contains(value) ||
                value == 0x200E || value == 0x200F || value == 0xFEFF
            scalars.append(isControl ? space : scalar)
        }
        let trimmed = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = String(trimmed.prefix(60))
        return name.isEmpty ? "Companion" : name
    }

    /// Mints the credential a pairing QR code carries: `omb_pair_` and 32
    /// random bytes as unpadded base64url, the shape `companion/src/devices.ts`
    /// mints and `PairingInvite` accepts.
    public static func makePairingQRCredential() -> String {
        let bytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        return "omb_pair_" + NativeAPNsProvider.base64URLEncode(bytes)
    }

    /// Mints a random six-digit manual pairing code using the system CSPRNG.
    public static func makePairingCode() -> String {
        var rng = SystemRandomNumberGenerator()
        let value = Int.random(in: 0..<1_000_000, using: &rng)
        return String(format: "%06d", value)
    }

    /// Builds a `botfleet-ios://pair?...` invite URL that round-trips through
    /// `PairingInvite.parse(_:)`, matching the desktop QR invite shape.
    public static func makePairingInviteURL(
        window: NativePairingWindow,
        advertisement: CompanionEndpointAdvertisement,
        fallbackAddress: String? = nil
    ) -> URL? {
        let primaryAddress = advertisement.endpoints.first?.url ?? fallbackAddress
        guard let address = primaryAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
              !address.isEmpty,
              Connection.parse(address) != nil else {
            return nil
        }

        var items = [URLQueryItem(name: "address", value: address)]
        if let token = window.qrCredential, !token.isEmpty {
            items.append(URLQueryItem(name: "token", value: token))
        } else if !window.code.isEmpty {
            items.append(URLQueryItem(name: "code", value: window.code))
        } else {
            return nil
        }
        // A code the server opened pairs the phone with the server, which a
        // phone already paired with this Mac keeps beside that pairing. The
        // mark travels in the link, because nothing else in it says so.
        if advertisement.isBridge {
            items.append(URLQueryItem(name: "role", value: "bridge"))
        }

        let trimmedName = advertisement.serverName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty {
            items.append(URLQueryItem(name: "name", value: trimmedName))
        }
        if !advertisement.hosts.isEmpty {
            items.append(URLQueryItem(name: "hosts", value: advertisement.hosts.joined(separator: ",")))
        }
        if !advertisement.endpoints.isEmpty,
           let data = try? JSONEncoder().encode(advertisement.endpoints) {
            let encoded = NativeAPNsProvider.base64URLEncode(data)
            if encoded.utf8.count <= 8_192 {
                items.append(URLQueryItem(name: "endpoints", value: encoded))
            }
        }

        var components = URLComponents()
        components.scheme = CompanionURLScheme.primary
        components.host = "pair"
        components.queryItems = items
        return components.url
    }

    /// Bounds the app's advertisement at the network boundary, as
    /// `companion/src/proxy.ts` (`endpointSnapshot`) does: a clamped name, no
    /// duplicate or out-of-range routes, and at most eight of each list.
    static func sanitizedAdvertisement(_ raw: CompanionEndpointAdvertisement) -> CompanionEndpointAdvertisement {
        var seenURLs = Set<String>()
        let endpoints = raw.endpoints.filter { endpoint in
            (0...maxAdvertisedEndpointPriority).contains(endpoint.priority) && seenURLs.insert(endpoint.url).inserted
        }
        var seenHosts = Set<String>()
        let hosts = raw.hosts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seenHosts.insert($0).inserted }
        return CompanionEndpointAdvertisement(
            serverName: String(raw.serverName.prefix(maxAdvertisedServerNameLength)),
            hosts: Array(hosts.prefix(maxAdvertisedEndpoints)),
            endpoints: Array(endpoints.prefix(maxAdvertisedEndpoints)),
            isBridge: raw.isBridge
        )
    }

    /// Resolves the request's bearer token to its paired device.  The
    /// header is parsed by the registry's one parser (as `devices.ts`
    /// insists: two parsers that disagree about what a credential looks
    /// like means a phone authenticates on one path and not the other),
    /// and only the token's digest is ever compared or kept.
    private func authenticatedDevice(_ request: CompanionHTTPRequest) -> CompanionDeviceRecord? {
        let token = CompanionDeviceRegistry.bearerToken(
            fromAuthorizationHeader: request.headerValue(for: "Authorization")
        )
        guard let device = deviceRegistry.authenticate(token: token) else { return nil }
        // `lastSeenAt` decorates a settings row; a failed write must never
        // stop an already-valid token from authenticating.
        let nowMs = clock().timeIntervalSince1970 * 1000
        if deviceRegistry.recordSeen(id: device.id, nowMs: nowMs) {
            persistLastSeenCoalesced(nowMs: nowMs)
        }
        return device
    }

    private func isAuthenticated(_ request: CompanionHTTPRequest) -> Bool {
        authenticatedDevice(request) != nil
    }

    /// Writes the paired fleet when a durable store is configured.
    /// Any successful write also carries every pending `lastSeenAt`
    /// sighting, so the coalesced flush restarts its window here.
    private func persistDevices() throws {
        guard let deviceStoreURL else { return }
        try deviceRegistry.persist(to: deviceStoreURL)
        lastSeenPersistedAtMs = clock().timeIntervalSince1970 * 1000
        lastSeenPersistPending = false
    }

    private func persistDevicesBestEffort() {
        try? persistDevices()
    }

    /// Batches `lastSeenAt` persistence across devices: the first
    /// sighting in a window writes immediately, later sightings only
    /// mark the fleet dirty until the window (`lastSeenWriteIntervalMs`
    /// since the last successful write) closes, when the next sighting
    /// flushes them all in one write.  At most one window of sightings
    /// is ever unwritten — the same bound the per-device throttle in
    /// `recordSeen` already accepts.
    private func persistLastSeenCoalesced(nowMs: Double) {
        if let lastSeenPersistedAtMs,
           nowMs - lastSeenPersistedAtMs <= CompanionDeviceRegistry.lastSeenWriteIntervalMs {
            lastSeenPersistPending = true
            return
        }
        persistDevicesBestEffort()
    }

    // MARK: - Configuration & State Mutation

    public func setAllowRemoteDesktopLaunch(_ allowed: Bool) {
        config.allowRemoteDesktopLaunch = allowed
    }

    /// Installs or removes the action `POST /api/desktop/open` runs once both
    /// BF-2489 gates pass (BF-2690).  Owner-side, like the gate setter above
    /// it: no device route reaches either, so a paired phone can neither
    /// install a launch action nor take one away.  With no action the route
    /// keeps answering `501`.
    public func setDesktopOpenAction(_ action: (@Sendable () async throws -> Void)?) {
        onDesktopOpen = action
    }

    public func currentConfig() -> CompanionServerConfig {
        config
    }

    /// Pairs a raw token the caller already holds, kept only as its
    /// digest.  An empty token is not a credential and is refused.
    public func addPairedToken(_ token: String) {
        guard !token.isEmpty, !deviceRegistry.contains(token: token),
              deviceRegistry.count < CompanionDeviceRegistry.maxDevices else { return }
        deviceRegistry.register(
            name: "Companion",
            token: token,
            nowMs: clock().timeIntervalSince1970 * 1000
        )
        persistDevicesBestEffort()
    }

    /// Every paired device, without its digest — what a settings page
    /// renders, as `list()` answers in `companion/src/devices.ts`.
    public func pairedDevices() -> [PairedDevice] {
        deviceRegistry.devices.map(\.publicDevice)
    }

    /// How many phones are paired, against `CompanionDeviceRegistry.maxDevices`.
    public var pairedDeviceCount: Int {
        deviceRegistry.count
    }

    /// Takes one phone's access away.  False when there was no such
    /// device, or when the revoked fleet could not be saved — in which
    /// case the device keeps its access rather than the file and the
    /// running server disagreeing about it.  A successful revoke also
    /// forgets the pairing replay, whose whole purpose is handing a
    /// just-minted token out again.
    @discardableResult
    public func revokeDevice(id: String) -> Bool {
        func persistRevocation() -> Bool {
            let before = deviceRegistry
            guard deviceRegistry.revoke(id: id) else { return false }
            do {
                try persistDevices()
                return true
            } catch {
                deviceRegistry = before
                return false
            }
        }
        // Hold both gates across the single persisted revocation. A failed
        // write leaves the registry and both outstanding authorizations valid.
        func revokeWindowAccess() -> Bool {
            windowApprovalAccess.authorization(for: id)?.revoke(ifPersisted: persistRevocation) ?? persistRevocation()
        }
        func revokeApprovalAccess() -> Bool {
            approvalAuthorizations[id]?.revoke(ifPersisted: revokeWindowAccess) ?? revokeWindowAccess()
        }
        let revoked = profileAuthorizations[id]?.revoke(ifPersisted: revokeApprovalAccess) ?? revokeApprovalAccess()
        guard revoked else { return false }
        windowApprovalAccess.install(nil, for: id)
        linkingApprovals[id] = nil
        profileAuthorizations.removeValue(forKey: id)
        approvalAuthorizations.removeValue(forKey: id)
        if let nativeChat { Task { await nativeChat.closeInteractions(deviceID: id) } }
        pairingReplay = nil
        terminateSSEStreams(forDeviceId: id)
        return true
    }

    /// Finishes every live SSE stream opened with this device's credential,
    /// and no other device's.  Finishing a continuation ends the socket
    /// task's `for await` loop, which then cancels its connection.
    private func terminateSSEStreams(forDeviceId deviceId: String) {
        let doomed = sseContinuationById.filter { $0.value.deviceId == deviceId }
        for (id, subscriber) in doomed {
            sseContinuationById.removeValue(forKey: id)
            subscriber.finish()
        }
    }

    /// Replaces what `GET /api/companion/endpoints` and the pairing response
    /// advertise, for when the app's routes change.
    public func setEndpointAdvertisement(_ advertisement: CompanionEndpointAdvertisement) {
        endpointAdvertisement = Self.sanitizedAdvertisement(advertisement)
    }

    /// Says which placement the Mac app has applied. Sent beside the routes
    /// from now on; nil, for an older app or a mode this build does not
    /// know, sends nothing and leaves the phone what it last read.
    public func setPlacement(_ mode: NativePlacementMode?) {
        appliedPlacement = mode
    }

    /// Opens a fresh pairing window with generated manual and QR credentials.
    @discardableResult
    public func openPairingWindow(
        ttl: TimeInterval = NativeCompanionServer.pairingWindowTTL,
        maxAttempts: Int = NativeCompanionServer.pairingMaxAttempts
    ) -> NativePairingWindow {
        let code = Self.makePairingCode()
        let qrCredential = Self.makePairingQRCredential()
        let expiresAt = clock().addingTimeInterval(ttl)
        let attempts = max(1, maxAttempts)
        pairingReplay = nil
        pairingCode = code
        pairingQRCredential = qrCredential
        pairingCodeExpiresAt = expiresAt
        pairingAttemptsRemaining = attempts
        return NativePairingWindow(
            code: code,
            qrCredential: qrCredential,
            expiresAt: expiresAt,
            attemptsRemaining: attempts
        )
    }

    /// Opens a pairing window for the Mac side to show on its own loopback
    /// page.  The code, and the QR credential when there is one, are
    /// credentials for `pairingWindowTTL` seconds; the first device that
    /// redeems either one spends both.  Opening a window replaces any earlier
    /// window and forgets its replay, as `companion/src/devices.ts`
    /// (`openPairing`) does.
    public func openPairingWindow(
        code: String,
        qrCredential: String? = nil,
        ttl: TimeInterval = NativeCompanionServer.pairingWindowTTL,
        maxAttempts: Int = NativeCompanionServer.pairingMaxAttempts
    ) {
        pairingReplay = nil
        pairingCode = code
        pairingQRCredential = qrCredential
        pairingCodeExpiresAt = clock().addingTimeInterval(ttl)
        pairingAttemptsRemaining = max(1, maxAttempts)
    }

    /// Returns the active pairing window snapshot, or `nil` when closed or expired.
    public func activePairingWindow() -> NativePairingWindow? {
        guard let expiry = pairingCodeExpiresAt, hasPairingCredential else { return nil }
        if clock() >= expiry {
            discardPairingWindow()
            return nil
        }
        return NativePairingWindow(
            code: pairingCode ?? "",
            qrCredential: pairingQRCredential,
            expiresAt: expiry,
            attemptsRemaining: pairingAttemptsRemaining
        )
    }

    /// Closes the open pairing window, so a code that is still on screen stops
    /// working at once.  It also forgets the replay, so a cancelled pairing
    /// cannot hand its token out again.
    public func closePairingWindow() {
        discardPairingWindow()
        pairingReplay = nil
    }

    /// Forgets the window's credentials and budget but keeps the replay, so
    /// a redeemed window can still answer its own lost reply.
    private func discardPairingWindow() {
        pairingCode = nil
        pairingQRCredential = nil
        pairingCodeExpiresAt = nil
        pairingAttemptsRemaining = 0
    }

    /// True when the window holds at least one credential to check against.
    private var hasPairingCredential: Bool {
        !(pairingCode ?? "").isEmpty || !(pairingQRCredential ?? "").isEmpty
    }

    /// Validates the `<streamId>:<seq>` cursor shape matching `SseCursorSchema` in `server/index.ts`.
    public static func isValidSSECursor(_ cursor: String) -> Bool {
        guard let colon = cursor.firstIndex(of: ":"),
              cursor.index(after: colon) < cursor.endIndex else { return false }
        let streamPart = cursor[..<colon]
        let seqPart = cursor[cursor.index(after: colon)...]
        guard !streamPart.isEmpty,
              streamPart.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) ||
                      $0 == 45 || $0 == 95
              }),
              !seqPart.isEmpty,
              seqPart.utf8.allSatisfy({ (48...57).contains($0) }) else {
            return false
        }
        return Int(seqPart) != nil
    }

    private enum ParsedSSECursor: Sendable {
        case valid(Int?)
        case invalid(CompanionHTTPResponse)
    }

    private func parseSinceCursor(_ request: CompanionHTTPRequest) -> ParsedSSECursor {
        let rawCursor = request.queryItems["since"] ?? request.headerValue(for: "Last-Event-ID")
        guard let rawCursor, !rawCursor.isEmpty else {
            return .valid(nil)
        }
        guard Self.isValidSSECursor(rawCursor) else {
            return .invalid(.error(400, "invalid_cursor"))
        }
        guard let colon = rawCursor.firstIndex(of: ":") else {
            return .invalid(.error(400, "invalid_cursor"))
        }
        let streamPart = String(rawCursor[..<colon])
        let seqPart = String(rawCursor[rawCursor.index(after: colon)...])
        guard streamPart == streamId, let seq = Int(seqPart) else {
            return .valid(nil)
        }
        return .valid(seq)
    }

    private func makeSSEHandshake(sinceSeq: Int?) -> (helloFrame: SSEFrame, replayedFrames: [SSEFrame]) {
        let resumed = sinceSeq != nil &&
            sinceSeq! <= lastEventSeq &&
            (sseReplayBuffer.isEmpty ? sinceSeq! == lastEventSeq : sseReplayBuffer[0].seq <= sinceSeq! + 1)
        let hello = SSEHelloPayload(
            kind: "hello",
            cursor: "\(streamId):\(lastEventSeq)",
            resumed: resumed
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = (try? encoder.encode(hello)) ??
            Data("{\"cursor\":\"\(streamId):\(lastEventSeq)\",\"kind\":\"hello\",\"resumed\":false}".utf8)
        let jsonText = String(data: jsonData, encoding: .utf8) ?? "{}"
        let helloFrame = SSEFrame(seq: lastEventSeq, value: "data: \(jsonText)\n\n")
        var replayedFrames: [SSEFrame] = []
        if resumed, let sinceSeq {
            replayedFrames = sseReplayBuffer.filter { $0.seq > sinceSeq }
        }
        return (helloFrame, replayedFrames)
    }

    /// Subscribes to Server-Sent Events emitted by the companion server.
    public func subscribeSSE() -> AsyncStream<String> {
        subscribeSSEWithIdentifier().stream
    }

    /// Subscribes on behalf of one paired device, so `revokeDevice` can
    /// finish this stream the moment that device loses access.
    func subscribeSSE(deviceId: String?) -> AsyncStream<String> {
        subscribeSSEWithIdentifier(deviceId: deviceId).stream
    }

    /// Subscribes to Server-Sent Events and returns the subscriber's id, so a
    /// caller that owns the transport can retire the subscription itself
    /// instead of waiting for the stream to terminate.
    func subscribeSSEWithIdentifier(deviceId: String? = nil, sinceSeq: Int? = nil) -> (stream: AsyncStream<String>, id: UUID) {
        subscribeToSSE(deviceId: deviceId, sinceSeq: sinceSeq) { $0.rendered(to: nil) }
    }

    func subscribeSSEFrames(deviceId: String, sinceSeq: Int? = nil) -> (stream: AsyncStream<SSEFrame>, id: UUID) {
        subscribeToSSE(deviceId: deviceId, sinceSeq: sinceSeq) { $0 }
    }

    private func subscribeToSSE<Element: Sendable>(
        deviceId: String?, sinceSeq: Int?, transform: @escaping @Sendable (SSEFrame) -> Element
    ) -> (stream: AsyncStream<Element>, id: UUID) {
        let id = UUID()
        let handshake = makeSSEHandshake(sinceSeq: sinceSeq)
        let streamCapacity = handshake.replayedFrames.isEmpty
            ? Self.sseBufferCapacity
            : Self.sseBufferCapacity + handshake.replayedFrames.count + 1
        let stream = AsyncStream<Element>(bufferingPolicy: .bufferingNewest(streamCapacity)) { continuation in
            func yield(_ frame: SSEFrame) { continuation.yield(transform(frame)) }
            sseContinuationById[id] = SSESubscriber(
                deviceId: deviceId, yield: yield, finish: { continuation.finish() }
            )
            yield(handshake.helloFrame)
            for replayed in handshake.replayedFrames {
                yield(replayed)
            }
            continuation.onTermination = { [weak self] _ in
                Task {
                    await self?.removeSSESubscriber(id: id)
                }
            }
        }
        return (stream, id)
    }

    private func removeSSESubscriber(id: UUID) {
        sseContinuationById.removeValue(forKey: id)
    }

    @discardableResult
    private func broadcastEncodableSSE<T: Encodable>(
        audience: NativeWindowApprovalAccess.Audience? = nil, _ buildPayload: (Int) -> T
    ) -> Int {
        lastEventSeq += 1
        let seq = lastEventSeq
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = buildPayload(seq)
        let data = (try? encoder.encode(payload)) ?? Data("{}".utf8)
        let jsonText = String(data: data, encoding: .utf8) ?? "{}"
        let window = audience.map {
            (audience: $0, noop: "id: \(streamId):\(seq)\ndata: {\"kind\":\"noop\",\"seq\":\(seq)}\n\n")
        }
        let frame = SSEFrame(seq: seq, value: "id: \(streamId):\(seq)\ndata: \(jsonText)\n\n", window: window)
        sseReplayBuffer.append(frame)
        if sseReplayBuffer.count > Self.sseReplayBufferCapacity {
            sseReplayBuffer.removeFirst(sseReplayBuffer.count - Self.sseReplayBufferCapacity)
        }
        for subscriber in sseContinuationById.values {
            subscriber.yield(frame)
        }
        return seq
    }

    /// The one Origin gate every request path shares - the router and the
    /// socket SSE path alike.  A native app sends no Origin; anything that
    /// does is a browser that has found this port, and a browser has no
    /// business on it, whatever the origin claims and however good the
    /// token behind it is.  Mirrors `companion/src/proxy.ts`.
    static func crossOriginRejection(for request: CompanionHTTPRequest) -> CompanionHTTPResponse? {
        if let origin = request.headerValue(for: "Origin"), !origin.isEmpty {
            return .error(403, "forbidden: cross-origin request")
        }
        return nil
    }

    /// Whether a socket `GET /api/events` request may stream, and as which
    /// device.  The Origin gate runs before any credential is looked at,
    /// exactly as in `handleRequest`; the socket path must not bypass it
    /// by streaming directly.
    enum EventsAuthorization {
        case authorized(deviceId: String, sinceSeq: Int?)
        case rejected(CompanionHTTPResponse)
    }

    func authorizeEventsStream(_ request: CompanionHTTPRequest) -> EventsAuthorization {
        if let rejection = Self.crossOriginRejection(for: request) {
            return .rejected(rejection)
        }
        guard let device = authenticatedDevice(request) else {
            return .rejected(.error(
                401,
                "pair this device from Phone settings in BotFleet on your computer"
            ))
        }
        switch parseSinceCursor(request) {
        case .valid(let sinceSeq):
            return .authorized(deviceId: device.id, sinceSeq: sinceSeq)
        case .invalid(let response):
            return .rejected(response)
        }
    }

    // MARK: - HTTP Request Router (Default-Deny Allowlist)

    /// Primary HTTP request entrypoint for both `NWConnection` and unit tests.
    /// Every route not explicitly listed on the companion allowlist returns `404 {"error":"no_route"}`.
    public func handleRequest(_ request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        await handleRequest(request, acceptedByListener: nil)
    }

    func handleRequest(
        _ request: CompanionHTTPRequest, acceptedByListener generation: UInt64?
    ) async -> CompanionHTTPResponse {
        let method = request.method.uppercased()
        let path = request.path

        // 0. Origin rejection, before any route or credential is looked at.
        if let rejection = Self.crossOriginRejection(for: request) {
            return rejection
        }

        // 1. Open routes (unauthenticated)
        if method == "GET" && path == "/api/health" {
            // `app` and `ready` are what the phone checks before it sends a
            // pairing credential (`CompanionClient.healthy`), the same pair
            // `companion/src/proxy.ts` answers with.  This actor serves every
            // route itself, so once it answers it is ready.
            struct HealthPayload: Encodable {
                let ok: Bool
                let status: String
                let app: String
                let ready: Bool
            }
            return .json(200, HealthPayload(ok: true, status: "healthy", app: Self.healthAppIdentity, ready: true))
        }

        if method == "POST" && path == "/api/pair" {
            return handlePair(request)
        }

        // 2. Bearer authentication check for all non-open routes
        guard let device = authenticatedDevice(request) else {
            return .error(401, "pair this device from Phone settings in BotFleet on your computer")
        }

        // 3. Default-deny allowlist dispatch
        switch (method, path) {
        case ("GET", "/api/fleet"):
            return handleGetFleet()

        case ("GET", "/api/bots"):
            guard let rawLimit = request.queryItems["messages"] else { return .json(200, bots) }
            guard rawLimit.utf8.count <= 10, let limit = Int(rawLimit), limit >= 0 else {
                return .error(400, "messages must be a non-negative whole number")
            }
            do {
                struct FleetEnvelope: Encodable {
                    let bots: [Bot]
                    let groups: [Room]
                    let usesChronologicalTranscript: Bool
                    let supportsDirectConversationSend: Bool?
                    let nativeChatTextOnly: Bool?
                    let supportsNativeBotProfile: Bool?
                    let supportsNativeTextFileSend: Bool?
                }
                var fleet = try await NativeDesktopFleetSource(database: database)
                    .snapshot(messageLimit: min(limit, 200)).fleet
                let hasFileStore = await database.nativeMacQueueAttachmentStore() != nil
                var windowAuthorization: NativeApprovalAuthorization?
                if let nativeChat {
                    Self.projectPairedBusy(await nativeChat.activeDestinations(), into: &fleet)
                    if limit > 0 {
                        let snapshot = await windowScopedApprovalMessages(for: device.id)
                        Self.projectApprovals(snapshot.messages, into: &fleet)
                        windowAuthorization = snapshot.authorization
                    }
                } else {
                    for index in fleet.bots.indices { fleet.bots[index].supportsScopedMessagePins = nil }
                    for index in fleet.groups.indices { fleet.groups[index].supportsScopedMessagePins = nil }
                }
                guard authenticatedDevice(request)?.id == device.id else {
                    return .error(401, "pair this device from Phone settings in BotFleet on your computer")
                }
                let pairedWrites = nativeChat == nil ? nil : true
                return .json(200, FleetEnvelope(
                    bots: fleet.bots, groups: fleet.groups, usesChronologicalTranscript: true,
                    supportsDirectConversationSend: pairedWrites, nativeChatTextOnly: pairedWrites,
                    supportsNativeBotProfile: pairedWrites,
                    supportsNativeTextFileSend: hasFileStore ? pairedWrites : nil
                )).requiringWindowAuthorization(windowAuthorization)
            } catch {
                return .error(500, "failed_to_load_fleet")
            }

        case ("GET", "/api/search"):
            return await handleSearch(request, deviceID: device.id)

        case ("GET", "/api/update/status"):
            guard let installedMacBuild else { return .error(404, "no_route") }
            return .json(200, MacUpdateStatus.localSparkle(installed: installedMacBuild))

        case ("GET", "/api/config"):
            return .json(200, config)

        case ("PUT", "/api/config"):
            return handlePutConfig(request)

        case ("GET", "/api/companion/mac-approval-link"), ("POST", "/api/companion/mac-approval-link"):
            return await approvalLink(request, device: device, generation: generation)

        case ("POST", "/api/companion/push-token"):
            return handleRegisterPushToken(request, deviceId: device.id, isLiveActivity: false)

        case ("POST", "/api/companion/live-activity"),
             ("POST", "/api/companion/live-activity-token"):
            return handleRegisterPushToken(request, deviceId: device.id, isLiveActivity: true)

        case ("GET", "/api/companion/push-health"):
            return await handlePushHealth()

        case ("GET", "/api/companion/endpoints"):
            return handleCompanionEndpoints(deviceId: device.id)

        case ("POST", "/api/desktop/open"):
            return await handleDesktopOpen(request)

        case ("POST", "/api/system/shutdown"):
            return await handleSystemShutdown(request)

        case ("GET", "/api/waits"):
            return await handleListNativeWaits(request)

        case ("POST", "/api/waits"):
            return await handleCreateNativeWait(request)

        case ("GET", "/api/events"):
            switch parseSinceCursor(request) {
            case .invalid(let errorResponse):
                return errorResponse
            case .valid(let sinceSeq):
                _ = await currentWindowAuthorization(for: device.id)
                guard authenticatedDevice(request)?.id == device.id else { return .error(401, "Pair this device again.") }
                let handshake = makeSSEHandshake(sinceSeq: sinceSeq)
                let frames = ([handshake.helloFrame] + handshake.replayedFrames)
                    .map { $0.rendered(to: device.id) }.joined()
                var headers = Self.privateResponseHeaders
                headers["Content-Type"] = "text/event-stream"
                headers["Cache-Control"] = "private, no-cache, no-store"
                headers["Connection"] = "keep-alive"
                return CompanionHTTPResponse(
                    statusCode: 200,
                    headers: headers,
                    body: Data(frames.utf8)
                )
            }

        default:
            if let attachment = Self.messageAttachmentRoute(request) {
                return await handleMessageAttachment(
                    attachment, request: request, deviceID: device.id, acceptedByListener: generation
                )
            }
            if method == "POST", nativeChat != nil, let botId = matchNativeBotProfile(path, action: "read") {
                guard generation == nil || generation == activeListenerGeneration else {
                    return .error(503, "Reconnect to the Mac to mark this chat as read.")
                }
                return await handleNativeBotRead(
                    botId: botId, request: request, deviceId: device.id, acceptedByListener: generation
                )
            }
            if method == "PATCH", nativeChat != nil, let botId = matchNativeBotProfile(path) {
                guard generation == nil || generation == activeListenerGeneration else {
                    return .error(503, "Reconnect to the Mac to edit bot settings.")
                }
                return await handleNativeBotProfile(
                    botId: botId, request: request, deviceId: device.id, acceptedByListener: generation
                )
            }
            if method == "PATCH", nativeChat != nil, let destination = matchNativeMessagePin(path) {
                guard generation == nil || generation == activeListenerGeneration else {
                    return .error(503, "Reconnect to the Mac to change this pin.")
                }
                return await handleNativeMessagePin(
                    destination: destination, request: request, deviceId: device.id, acceptedByListener: generation
                )
            }
            if method == "DELETE", let waitId = matchNativeWaitDeleteRoute(path: path) {
                return await handleCancelNativeWait(id: waitId)
            }
            if method == "POST", let nativeChat, let route = matchNativeChatRoute(path) {
                return await handleNativeChatRoute(
                    route, request: request, deviceID: device.id, broker: nativeChat, acceptedByListener: generation
                )
            }
            if let threadRoute = matchThreadRoute(method: method, path: path) {
                return await handleThreadRoute(threadRoute, request: request)
            }
            // Default deny: anything unlisted returns 404 {"error":"no_route"} so a stolen token cannot map the API.
            return .error(404, "no_route")
        }
    }

    // MARK: - Route Handlers

    private enum PinDestination {
        case bot(String)
        case room(String)
    }

    private func matchNativeMessagePin(_ path: String) -> PinDestination? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0].isEmpty, parts[1] == "api", parts[4] == "message-pin",
              Self.isValidPairedChatIdentifier(String(parts[3])) else { return nil }
        switch parts[2] {
        case "bots": return .bot(String(parts[3]))
        case "groups": return .room(String(parts[3]))
        default: return nil
        }
    }

    private func handleNativeMessagePin(
        destination: PinDestination, request: CompanionHTTPRequest, deviceId: String, acceptedByListener generation: UInt64?
    ) async -> CompanionHTTPResponse {
        guard request.queryItems.isEmpty, let data = request.body, data.count <= 4_096,
              let fields = try? JSONDecoder().decode(NativeMessagePinBody.self, from: data),
              Self.isValidPairedChatIdentifier(fields.threadID),
              fields.pinnedMessageId != nil || fields.expectedPinnedMessageId != nil,
              [fields.pinnedMessageId, fields.expectedPinnedMessageId].compactMap({ $0 })
                  .allSatisfy(Self.isValidPairedChatIdentifier) else {
            return .error(400, "A pin needs a conversation and both pin values.")
        }
        // Pin writes share the revocation and listener fence used by profile writes.
        let authorization = profileAuthorizations[deviceId] ?? NativeBotProfileAuthorization()
        profileAuthorizations[deviceId] = authorization
        do {
            switch destination {
            case .bot(let botId):
                try await database.setNativeBotMessagePin(
                    botId: botId, threadId: fields.threadID, pinnedMessageId: fields.pinnedMessageId,
                    expectedPinnedMessageId: fields.expectedPinnedMessageId, authorization: authorization
                )
            case .room(let roomId):
                try await database.setNativeRoomMessagePin(
                    roomId: roomId, threadId: fields.threadID, pinnedMessageId: fields.pinnedMessageId,
                    expectedPinnedMessageId: fields.expectedPinnedMessageId, authorization: authorization
                )
            }
            guard authenticatedDevice(request)?.id == deviceId else { return .error(401, "Pair this device again.") }
            guard profileAuthorizations[deviceId] === authorization,
                  generation == nil || generation == activeListenerGeneration else {
                return .error(503, "Reconnect to the Mac to change this pin.")
            }
            return .json(200, ["ok": true])
        } catch is NativeBotProfileAuthorization.Revoked {
            return authenticatedDevice(request)?.id == deviceId
                ? .error(503, "Reconnect to the Mac to change this pin.")
                : .error(401, "Pair this device again.")
        } catch let error as NativeBotMessagePinError {
            switch error {
            case .invalidIDs: return .error(400, error.localizedDescription)
            case .botMissing, .messageMissing: return .error(404, error.localizedDescription)
            case .wrongThread, .pinChanged: return .error(409, error.localizedDescription)
            }
        } catch let error as NativeRoomMessagePinError {
            switch error {
            case .invalidIDs: return .error(400, error.localizedDescription)
            case .roomMissing, .messageMissing: return .error(404, error.localizedDescription)
            case .wrongThread, .pinChanged: return .error(409, error.localizedDescription)
            }
        } catch {
            return .error(500, "The Mac couldn’t save this pin.")
        }
    }

    private func handleNativeBotRead(
        botId: String, request: CompanionHTTPRequest, deviceId: String, acceptedByListener generation: UInt64?
    ) async -> CompanionHTTPResponse {
        guard request.queryItems.isEmpty, let data = request.body, data.count <= 4_096,
              let fields = try? JSONDecoder().decode(NativeReadBody.self, from: data),
              Self.isValidPairedChatIdentifier(fields.threadID) else {
            return .error(400, "Marking a chat as read requires its conversation.")
        }
        let authorization = profileAuthorizations[deviceId] ?? NativeBotProfileAuthorization()
        profileAuthorizations[deviceId] = authorization
        do {
            try await database.markPairedNativeBotRead(
                botId: botId, threadId: fields.threadID, authorization: authorization
            )
            guard authenticatedDevice(request)?.id == deviceId else { return .error(401, "Pair this device again.") }
            guard profileAuthorizations[deviceId] === authorization,
                  generation == nil || generation == activeListenerGeneration else {
                return .error(503, "Reconnect to the Mac to mark this chat as read.")
            }
            return .json(200, ["ok": true])
        } catch is NativeBotProfileAuthorization.Revoked {
            return authenticatedDevice(request)?.id == deviceId
                ? .error(503, "Reconnect to the Mac to mark this chat as read.")
                : .error(401, "Pair this device again.")
        } catch is NativeBotOrganizationError {
            return .error(409, "Refresh this conversation before marking it as read.")
        } catch {
            return .error(500, "The Mac couldn’t mark this chat as read.")
        }
    }

    private func matchNativeBotProfile(_ path: String, action: String = "profile") -> String? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0].isEmpty, parts[1] == "api", parts[2] == "bots", parts[4] == action,
              let id = String(parts[3]).removingPercentEncoding,
              NativeBotProfile.isValidBotId(id) else { return nil }
        return id
    }

    private func handleNativeBotProfile(
        botId: String, request: CompanionHTTPRequest, deviceId: String, acceptedByListener generation: UInt64?
    ) async -> CompanionHTTPResponse {
        struct Fields: Decodable {
            let name: String?
            let title: String?
            let description: String?
            let notifications: Bool?
            // Write validation uses the raw string. AvatarCrop's tolerant wire
            // decoder defaults new or unknown values for roster reads.
            let avatarCrop: String?
        }
        guard request.queryItems.isEmpty, let body = request.body, body.count <= 32_768,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
              !object.isEmpty, !object.values.contains(where: { $0 is NSNull }),
              Set(object.keys).isSubset(of: ["name", "title", "description", "notifications", "avatarCrop"]),
              let fields = try? JSONDecoder().decode(Fields.self, from: body) else {
            return .error(400, "Edit only a bot’s name, title, description, notifications, or built-in avatar.")
        }
        let avatarCrop = fields.avatarCrop.flatMap(AvatarCrop.init(rawValue:))
        guard fields.avatarCrop == nil || avatarCrop?.isNativeProfileChoice == true else {
            return .error(400, "Choose Mascot or TV-Face for the bot’s avatar.")
        }
        let authorization = profileAuthorizations[deviceId] ?? NativeBotProfileAuthorization()
        profileAuthorizations[deviceId] = authorization
        do {
            var bot = try await database.updatePairedBotProfile(
                id: botId, patch: BotProfilePatch(
                    name: fields.name, title: fields.title, description: fields.description,
                    notifications: fields.notifications, avatarCrop: avatarCrop
                ), authorization: authorization
            )
            guard authenticatedDevice(request)?.id == deviceId else {
                return .error(401, "Pair this device again.")
            }
            guard profileAuthorizations[deviceId] === authorization,
                  generation == nil || generation == activeListenerGeneration else {
                return .error(503, "Reconnect to the Mac to edit bot settings.")
            }
            struct Response: Encodable { let bot: Bot }
            bot.supportsScopedMessagePins = NativeDesktopFleetSource.supportsBotMessagePins(bot)
            return .json(200, Response(bot: bot))
        } catch is NativeBotProfileAuthorization.Revoked {
            return authenticatedDevice(request)?.id == deviceId
                ? .error(503, "Reconnect to the Mac to edit bot settings.")
                : .error(401, "Pair this device again.")
        } catch let error as NativeDesktopBotManagementError {
            return .error(400, error.localizedDescription)
        } catch DatabaseError.notFound {
            return .error(404, "No such bot.")
        } catch {
            return .error(500, "The Mac couldn’t save the bot settings.")
        }
    }

    /// A successful redemption that named a `pairRequestId`.  The credential
    /// is kept only as its digest; the token is the raw bearer held only in
    /// this replay (the registry keeps just its digest), and only until
    /// the window's original expiry.
    private struct PairingReplay: Sendable {
        let requestId: String
        let credentialDigest: String
        /// The redeemed window's original expiry, not redemption time plus
        /// the TTL.
        let expiresAt: Date
        let token: String
        let device: PairedDevice
    }

    /// Redeems either pairing credential for a device token, mirroring
    /// `companion/src/devices.ts` (`redeem`) and `companion/src/proxy.ts`.
    ///
    /// A closed or expired window answers 401, as the Node sidecar does, not
    /// 503: the phone reads 502-504 as a dead route and moves on
    /// (`ConnectionAdvice.shouldTryAnotherRoute`), which turned "this window
    /// is closed" into "couldn't reach this computer".
    private func handlePair(_ request: CompanionHTTPRequest) -> CompanionHTTPResponse {
        // The phone sends a six-digit credential as `code` and the QR
        // credential as `credential` (`CompanionClient.pair`).  Either one is
        // checked against both of the window's credentials.
        struct PairRequest: Decodable {
            let code: String?
            let credential: String?
            let deviceName: String?
            let pairRequestId: String?
        }
        guard let body = request.body,
              let payload = try? JSONDecoder().decode(PairRequest.self, from: body) else {
            return .error(400, "invalid_pair_request")
        }
        let presented = payload.credential ?? payload.code ?? ""
        guard !presented.isEmpty else {
            return .error(400, "invalid_pair_request")
        }
        guard presented.utf8.count <= CompanionFieldLimits.pairingCode else {
            return .error(400, "pairing_code_too_long")
        }
        let requestId = Self.validPairRequestId(payload.pairRequestId)
        let presentedDigest = Self.pairingCredentialDigest(presented)
        let now = clock()

        // A reply lost in transit is recoverable: the same request id with the
        // same credential gets the same answer until the window's original
        // expiry.  It spends no guess and touches no window.  A different
        // credential falls through to the checks below, which refuse it.
        if let replay = pairingReplay, now >= replay.expiresAt {
            pairingReplay = nil
        }
        if let requestId,
           let replay = pairingReplay,
           Self.constantTimeEquals(replay.requestId, requestId),
           Self.constantTimeEquals(replay.credentialDigest, presentedDigest) {
            // A token taken away since must not come back through a replay.
            guard deviceRegistry.contains(token: replay.token) else {
                pairingReplay = nil
                return .error(401, "pairing_unavailable")
            }
            return pairResponse(token: replay.token, device: replay.device)
        }

        // Fail closed.  With no open pairing window there is no credential to
        // check against, and skipping the check would mint a working bearer
        // token for the first unauthenticated caller on the socket.
        guard let expiry = pairingCodeExpiresAt, hasPairingCredential else {
            return .error(401, "pairing_unavailable")
        }
        if now >= expiry {
            discardPairingWindow()
            return .error(401, "pairing_code_expired")
        }
        guard pairingAttemptsRemaining > 0 else {
            closePairingWindow()
            return .error(429, "pairing_attempts_exhausted")
        }
        // Both comparisons always run, and a wrong guess at either variant
        // spends the one shared budget.
        let matchesCode = Self.matchesPairingCredential(presented, pairingCode)
        let matchesQRCredential = Self.matchesPairingCredential(presented, pairingQRCredential)
        guard matchesCode || matchesQRCredential else {
            pairingAttemptsRemaining -= 1
            if pairingAttemptsRemaining <= 0 {
                closePairingWindow()
                return .error(429, "pairing_attempts_exhausted")
            }
            return .error(403, "invalid_pairing_code")
        }

        // After the credential, not before: checked first, a full fleet
        // would answer every wrong guess without spending its budget.
        // The window survives, so removing a phone and presenting the
        // same credential again still works, as in `devices.ts`.
        guard deviceRegistry.count < CompanionDeviceRegistry.maxDevices else {
            return .error(401, "too_many_paired_devices")
        }

        // One window, one device: redeeming either credential spends both.
        discardPairingWindow()
        // 32 random bytes, not a UUID: this token is the credential for
        // the device port once the socket leaves loopback.
        let tokenBytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let issuedToken = "bf_tok_" + NativeAPNsProvider.base64URLEncode(tokenBytes)
        let pairedAtMs = now.timeIntervalSince1970 * 1000.0
        let record = deviceRegistry.register(
            name: Self.cleanDeviceName(payload.deviceName),
            token: issuedToken,
            nowMs: pairedAtMs
        )
        // A device that lives in memory but not on disk is paired until
        // the next restart and then silently is not.  Roll the pairing
        // back and say so, so the person retries now instead of
        // discovering it days later.
        do {
            try persistDevices()
        } catch {
            deviceRegistry.revoke(id: record.id)
            return .error(500, "pairing_persist_failed")
        }
        let device = record.publicDevice
        // The replay outlives the window, but only to its original expiry.
        if let requestId {
            pairingReplay = PairingReplay(
                requestId: requestId,
                credentialDigest: presentedDigest,
                expiresAt: expiry,
                token: issuedToken,
                device: device
            )
        }
        return pairResponse(token: issuedToken, device: device)
    }

    /// The envelope the phone decodes as `PairResponse`: `token`, `device`
    /// and `serverName`, with `hosts` and `endpoints` absent rather than
    /// empty when there is nothing to advertise, as in `companion/src/proxy.ts`.
    private func pairResponse(token: String, device: PairedDevice) -> CompanionHTTPResponse {
        struct PairEnvelope: Encodable {
            let token: String
            let device: PairedDevice
            let serverName: String
            let hosts: [String]?
            let endpoints: [CompanionEndpoint]?
            let placement: NativePlacementMode?
        }
        let advertisement = endpointAdvertisement
        return .json(200, PairEnvelope(
            token: token,
            device: device,
            serverName: advertisement.serverName,
            hosts: advertisement.hosts.isEmpty ? nil : advertisement.hosts,
            endpoints: advertisement.endpoints.isEmpty ? nil : advertisement.endpoints,
            placement: appliedPlacement
        ))
    }

    /// Answers `GET /api/companion/endpoints` from the app's advertisement
    /// alone, in the shape the phone decodes as `CompanionConnectionMetadata`.
    /// Nothing here reads the request, so a forged `Host` or
    /// `X-Forwarded-Host` cannot steer a phone to another address.
    private func handleCompanionEndpoints(deviceId: String) -> CompanionHTTPResponse {
        struct EndpointSnapshot: Encodable {
            let serverName: String
            let endpoints: [CompanionEndpoint]
            let placement: NativePlacementMode?
            let approvalPairingId: String
        }
        return .json(200, EndpointSnapshot(
            serverName: endpointAdvertisement.serverName,
            endpoints: endpointAdvertisement.endpoints,
            placement: appliedPlacement,
            approvalPairingId: deviceId
        ))
    }

    private func handleGetFleet() -> CompanionHTTPResponse {
        struct FleetSummary: Encodable {
            let bots: [CompanionBotRecord]
            let pairedDevices: Int
            let pushTokensRegistered: Int
        }
        let summary = FleetSummary(
            bots: bots,
            pairedDevices: deviceRegistry.count,
            pushTokensRegistered: deviceRegistry.pushTokens().count
        )
        return .json(200, summary)
    }

    private func handleSearch(_ request: CompanionHTTPRequest, deviceID: String) async -> CompanionHTTPResponse {
        let query = request.queryItems["q"] ?? request.queryItems["query"] ?? ""
        let threadId = request.queryItems["threadId"]
        guard query.utf8.count <= CompanionFieldLimits.searchQuery else {
            return .error(400, "query_too_long")
        }
        if let threadId, threadId.utf8.count > CompanionFieldLimits.searchThreadId {
            return .error(400, "thread_id_too_long")
        }
        // `sqlite3_bind_int` takes an `Int32`, so an unclamped value would trap
        // the process, and a negative one would become `LIMIT -1` (no limit).
        let requestedLimit = request.queryItems["limit"].flatMap(Int.init) ?? Self.defaultSearchLimit
        let limit = min(max(requestedLimit, 1), Self.maxSearchLimit)

        do {
            let page = try await NativeDesktopFleetSource(database: database).fleetSearchPage(query, threadId: threadId, limit: limit)
            guard authenticatedDevice(request)?.id == deviceID else {
                return .error(401, "Pair this device again.")
            }
            return .json(200, CompanionSearchResponse(
                results: page.results.map(CompanionSearchItem.init(from:)), hits: page.hits
            ))
        } catch {
            return .error(500, "search_failed")
        }
    }

    private func handlePutConfig(_ request: CompanionHTTPRequest) -> CompanionHTTPResponse {
        struct ConfigPatch: Decodable {
            let allowRemoteDesktopLaunch: Bool?
            let autoUpdateEnabled: Bool?
            let roomTerminology: String?
        }
        guard let body = request.body,
              let patch = try? JSONDecoder().decode(ConfigPatch.self, from: body) else {
            return .error(400, "invalid_config_body")
        }
        // BF-2489: the desktop-launch gate is an owner-side Mac setting
        // (`server/knob-map.ts` -> `server.allowRemoteDesktopLaunch`), and the
        // companion proxy replays a phone request over loopback, so a phone
        // that could write it would clear both gates of `POST /api/desktop/open`.
        // It stays settable through the owner-side `setAllowRemoteDesktopLaunch`.
        if patch.allowRemoteDesktopLaunch != nil {
            return .error(403, "allowRemoteDesktopLaunch can only be changed on your computer")
        }
        if let autoUpdate = patch.autoUpdateEnabled {
            config.autoUpdateEnabled = autoUpdate
        }
        if let terminology = patch.roomTerminology {
            guard terminology.utf8.count <= CompanionFieldLimits.roomTerminology else {
                return .error(400, "room_terminology_too_long")
            }
            config.roomTerminology = terminology
        }
        return .json(200, config)
    }

    private func handleRegisterPushToken(
        _ request: CompanionHTTPRequest,
        deviceId: String,
        isLiveActivity: Bool
    ) -> CompanionHTTPResponse {
        guard let body = request.body,
              let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return .error(400, "invalid_json")
        }
        if isLiveActivity {
            let unsupportedKey = json.keys.first(where: { $0 != "token" && $0 != "kind" })
            if let unsupportedKey {
                return .error(400, "\(unsupportedKey) is not part of a Live Activity token registration")
            }
            if let rawKind = json["kind"] {
                guard let kind = rawKind as? String else {
                    return .error(400, "kind must be a string")
                }
                guard kind == LiveActivityTokenKind.pushToStart.rawValue else {
                    return .error(400, "only push-to-start Live Activity tokens are supported")
                }
            }
        } else {
            let unsupportedKey = json.keys.first(where: { $0 != "token" })
            if let unsupportedKey {
                return .error(400, "\(unsupportedKey) is not part of a token registration")
            }
        }
        guard let token = json["token"] as? String,
              let normalizedToken = CompanionDeviceRegistry.normalizedPushToken(token) else {
            return .error(400, "that push token is not usable")
        }
        guard normalizedToken.utf8.count <= CompanionFieldLimits.pushToken else {
            return .error(400, "token_too_long")
        }
        let before = deviceRegistry
        let updated = isLiveActivity
            ? deviceRegistry.setLiveActivityToken(id: deviceId, token: normalizedToken)
            : deviceRegistry.setPushToken(id: deviceId, token: normalizedToken)
        guard updated else {
            return .error(400, "that push token is not usable")
        }
        do {
            try persistDevices()
        } catch {
            deviceRegistry = before
            return .error(500, "push_token_persist_failed")
        }
        return .json(200, ["ok": true])
    }

    private func handlePushHealth() async -> CompanionHTTPResponse {
        let count = deviceRegistry.pushTokens().count
        if let provider = apnsProvider {
            let snapshot = await provider.healthSnapshot(tokensRegistered: count)
            return .json(200, snapshot)
        }
        let unconfigured = PushSenderHealth(
            configured: false,
            production: nil,
            tokensRegistered: count,
            sent: 0,
            failed: 0,
            lastSentAt: nil,
            lastErrorAt: nil,
            lastError: nil,
            keyRejected: nil,
            dropped: 0
        )
        return .json(200, unconfigured)
    }

    /// Builds an APNs alert payload matching `apnsPayload` in `companion/src/apns.ts`
    /// so iOS `PushDeliveryLedger` correlates closed-app alerts with replayed SSE frames.
    public static func buildAPNsAlertPayload(notification: NotificationFrame, seq: Int) -> [String: Any] {
        let category = NotificationCategoryIdentifier.forKind(notification.kind)
        let interruptionLevel = notification.isBlocking ? "time-sensitive" : "active"
        let relevanceScore: Double
        switch notification.kind {
        case "approval": relevanceScore = 1.0
        case "question": relevanceScore = 0.9
        case "takeover": relevanceScore = 0.7
        case "routine-failed": relevanceScore = 0.6
        case "done": relevanceScore = 0.4
        default: relevanceScore = 0.3
        }
        var aps: [String: Any] = [
            "alert": [
                "title": notification.title,
                "body": notification.body,
            ],
            "sound": "default",
            "category": category,
            "interruption-level": interruptionLevel,
            "relevance-score": relevanceScore,
            "mutable-content": 1,
            "content-available": 1,
        ]
        if !notification.threadId.isEmpty {
            aps["thread-id"] = notification.threadId
        }
        var payload: [String: Any] = [
            "aps": aps,
            "threadId": notification.threadId,
            "botId": notification.botId,
            "kind": notification.kind,
            "seq": seq,
        ]
        if let requestId = notification.requestId, !requestId.isEmpty {
            payload["requestId"] = requestId
        }
        if let tool = notification.tool, !tool.isEmpty {
            payload["tool"] = tool
        }
        return payload
    }

    private static func parseAPNsErrorReason(from data: Data) -> String? {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reason = json["reason"] as? String,
              !reason.isEmpty else {
            return nil
        }
        return reason
    }

    // Never dispatch an engine's raw permission event. This runs only after
    // the paired broker has opened an answerable, explicitly scoped card.
    private func notifyInteraction(
        _ message: Message, threadID: String, generation: UInt64, windowAudience: NativeWindowApprovalAccess.Audience? = nil
    ) async {
        guard let card = message.card, let requestID = card.requestId,
              let stored = try? await database.loadThread(id: threadID),
              stored.id.utf8.elementsEqual(threadID.utf8), let botID = stored.botId,
              let fleet = try? await NativeDesktopFleetSource(database: database).snapshot(messageLimit: 0).fleet,
              let bot = fleet.bots.first(where: { $0.id.utf8.elementsEqual(botID.utf8) }),
              bot.notifications, !bot.isOff,
              await interactionIsPending(message, threadID: threadID, generation: generation, windowAudience: windowAudience) else { return }
        let notification = NotificationFrame(
            kind: card.isPermission ? "approval" : "question",
            botId: bot.id, botName: "BotFleet", threadId: threadID, title: "BotFleet Needs You",
            body: card.isPermission ? "Review a pending approval." : "Choose an answer in BotFleet.",
            requestId: requestID
        )
        let seq = broadcastEncodableSSE(audience: windowAudience) {
            SSENotifyFramePayload(kind: "notify", seq: $0, notification: notification)
        }
        if let relay = approvalRelay {
            // Share failures only within this broadcast. Never treat an earlier
            // successful probe as authority to disclose a new approval.
            var unavailable = Set<[String]>()
            for device in deviceRegistry.devices {
                guard let link = device.approvalRelay,
                      windowAudience?.permits(deviceID: device.id) != false,
                      !sseContinuationById.values.contains(where: { $0.deviceId == device.id }) else { continue }
                let route = [link.recordID, link.hostID, link.gateOrigin, link.bridgeOrigin]
                guard !unavailable.contains(route) else { continue }
                guard let send = await relay.prepare(link) else {
                    unavailable.insert(route)
                    continue
                }
                guard await interactionIsPending(message, threadID: threadID, generation: generation, windowAudience: windowAudience) else { return }
                guard windowAudience?.permits(deviceID: device.id) != false, deviceRegistry.devices.contains(where: {
                    $0.id == device.id && $0.tokenHash == device.tokenHash && $0.approvalRelay == link
                }), !sseContinuationById.values.contains(where: { $0.deviceId == device.id }),
                    let body = NativeApprovalActivity.relayBody(
                        bot: bot, threadID: threadID, message: message, device: device, now: clock()
                    ) else { continue }
                _ = send(body, device.id, windowAudience)
            }
        }
        guard windowAudience == nil else { return }
        guard let provider = apnsProvider, !(await provider.isKeyRejected) else { return }
        let starts = Dictionary(deviceRegistry.liveActivityTokens().map { ($0.deviceId, $0.token) }, uniquingKeysWith: { first, _ in first })
        let alerts = Dictionary(deviceRegistry.pushTokens().map { ($0.deviceId, $0.token) }, uniquingKeysWith: { first, _ in first })
        for id in Set(starts.keys).union(alerts.keys) {
            guard !deviceRegistry.devices.contains(where: { $0.id == id && $0.approvalRelay != nil }),
                  !sseContinuationById.values.contains(where: { $0.deviceId == id }) else { continue }
            let now = clock()
            let activity = starts[id].flatMap { _ in
                NativeApprovalActivity.payload(bot: bot, threadID: threadID, message: message, deviceID: id, now: now)
            }
            let live = activity != nil
            guard let token = live ? starts[id] : alerts[id] else { continue }
            var payload = activity ?? Self.buildAPNsAlertPayload(notification: notification, seq: seq)
            if !live, card.isPermission {
                payload["approvalPairingId"] = id
            }
            do {
                var request = try await provider.buildPushRequest(
                    deviceToken: token, payload: payload, pushType: live ? "liveactivity" : "alert",
                    priority: 10, topic: live ? provider.bundleId + ".push-type.liveactivity" : nil, now: now
                )
                // A queued alert can outlive the provider's original decision.
                request.setValue("0", forHTTPHeaderField: "apns-expiration")
                guard await interactionIsPending(message, threadID: threadID, generation: generation) else { return }
                let recipients = live ? deviceRegistry.liveActivityTokens() : deviceRegistry.pushTokens()
                guard recipients.contains(where: { $0.deviceId == id && $0.token == token }),
                      !deviceRegistry.devices.contains(where: { $0.id == id && $0.approvalRelay != nil }),
                      !sseContinuationById.values.contains(where: { $0.deviceId == id }) else { continue }
                let (status, data) = try await apnsTransport(request)
                if (200...299).contains(status) {
                    await provider.recordSendSuccess(at: clock())
                    continue
                }
                let reason = Self.parseAPNsErrorReason(from: data)
                let rejected = status == 403 && reason == "InvalidProviderToken"
                await provider.recordSendFailure(reason: "HTTP \(status)", isKeyRejected: rejected, at: clock())
                if rejected { return }
                if status == 410 || (status == 400 && ["BadDeviceToken", "Unregistered", "DeviceTokenNotForTopic"].contains(reason ?? "")) {
                    let cleared = live
                        ? deviceRegistry.clearLiveActivityToken(id: id, rejected: token)
                        : deviceRegistry.clearPushToken(id: id, rejected: token)
                    if cleared { persistDevicesBestEffort() }
                }
            } catch {
                await provider.recordSendFailure(reason: "Approval delivery failed", at: clock())
            }
        }
    }

    private func approvalLink(
        _ request: CompanionHTTPRequest, device: CompanionDeviceRecord, generation: UInt64?
    ) async -> CompanionHTTPResponse {
        let disabled = CompanionHTTPResponse.json(200, ["enabled": false])
        let stale = CompanionHTTPResponse.error(409, "Check the current pairing and try again.")
        guard generation == nil || generation == activeListenerGeneration, !Task.isCancelled else { return stale }
        guard request.queryItems.isEmpty else { return .error(400, "Unexpected link parameters.") }
        if request.method == "GET" {
            guard let link = device.approvalRelay else { return disabled }
            guard let approvalRelay, await approvalRelay.saved(link) != nil,
                  generation == nil || generation == activeListenerGeneration,
                  let current = authenticatedDevice(request), current.id == device.id,
                  current.approvalRelay == link else { return stale }
            return link.receipt(for: current)
        }

        struct Change: Decodable {
            let enabled: Bool
            let bridgeOrigin, tokenKind: String?
        }
        guard let data = request.body, data.count <= 1024,
              let change = try? JSONDecoder().decode(Change.self, from: data),
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(fields.keys) == (change.enabled ? ["enabled", "bridgeOrigin", "tokenKind"] : ["enabled"])
        else { return .error(400, "Invalid approval link.") }
        guard (change.bridgeOrigin?.utf8.count ?? 0) <= 320,
              (change.tokenKind?.utf8.count ?? 0) <= 16 else {
            return .error(400, "approval_link_field_too_long")
        }

        func save(_ link: NativeMacApprovalRelay.Link?, authorization: NativeApprovalAuthorization? = nil) -> Bool {
            func persistLink() -> Bool {
                let before = deviceRegistry
                guard deviceRegistry.setApprovalRelay(id: device.id, link: link) else { return false }
                do { try persistDevices(); return true }
                catch { deviceRegistry = before; return false }
            }
            let saved = windowApprovalAccess.authorization(for: device.id)?.revoke(ifPersisted: persistLink) ?? persistLink()
            if saved {
                windowApprovalAccess.install(activeListenerGeneration == nil ? nil : authorization, for: device.id)
            }
            return saved
        }
        let failed = CompanionHTTPResponse.error(500, "Could not save the approval link.")
        guard change.enabled else {
            linkingApprovals[device.id] = nil
            return device.approvalRelay == nil || save(nil) ? disabled : failed
        }
        guard let origin = change.bridgeOrigin, MacApprovalLink.canonicalBridgeOrigin(origin) == origin,
              let kind = change.tokenKind.flatMap(MacApprovalLink.TokenKind.init(rawValue:))
        else { return .error(400, "Choose a paired HTTPS server.") }
        guard let approvalRelay, let token = kind == .pushToStart ? device.liveActivityToken : device.pushToken,
              linkingApprovals[device.id] == nil else { return stale }
        let attempt = UUID()
        linkingApprovals[device.id] = attempt
        defer { if linkingApprovals[device.id] == attempt { linkingApprovals[device.id] = nil } }
        let authorization = NativeApprovalAuthorization()
        guard let link = await approvalRelay.resolve(origin),
              await approvalRelay.saved(link, observing: authorization) != nil,
              authorization.isAuthorized, !Task.isCancelled,
              linkingApprovals[device.id] == attempt,
              generation == nil || generation == activeListenerGeneration,
              let current = authenticatedDevice(request), current.id == device.id,
              (kind == .pushToStart ? current.liveActivityToken : current.pushToken) == token else { return stale }
        guard save(link, authorization: authorization) else { return failed }
        guard authorization.isAuthorized else { return stale }
        return link.receipt(for: current, token: token)
    }

    private func interactionIsPending(
        _ message: Message, threadID: String, generation: UInt64, windowAudience: NativeWindowApprovalAccess.Audience? = nil
    ) async -> Bool {
        let current = await approvalMessages(includeAnyWindow: windowAudience != nil)[Data(threadID.utf8)] ?? []
        return approvalDeliveryGeneration == generation && !Task.isCancelled
            && windowAudience?.isEmpty != true
            && current.contains { $0.id.utf8.elementsEqual(message.id.utf8) && $0.card == message.card && $0.card?.isPending == true }
    }

    private func restoreWindowApprovalAccess(generation: UInt64) async {
        guard let approvalRelay else { return }
        for device in deviceRegistry.devices {
            guard activeListenerGeneration == generation, !Task.isCancelled else { return }
            guard let link = device.approvalRelay else { continue }
            let authorization = NativeApprovalAuthorization()
            guard await approvalRelay.saved(link, observing: authorization) != nil,
                  activeListenerGeneration == generation, !Task.isCancelled, authorization.isAuthorized,
                  windowApprovalAccess.authorization(for: device.id) == nil,
                  deviceRegistry.devices.contains(where: {
                      $0.id == device.id && $0.tokenHash == device.tokenHash && $0.approvalRelay == link
                  }) else { continue }
            windowApprovalAccess.install(authorization, for: device.id)
        }
    }

    /// Also validate at access boundaries when another process changed the store.
    private func currentWindowAuthorization(for deviceID: String) async -> NativeApprovalAuthorization? {
        guard let authorization = windowApprovalAccess.authorization(for: deviceID), authorization.isAuthorized,
              let approvalRelay,
              let link = deviceRegistry.devices.first(where: { $0.id == deviceID })?.approvalRelay else { return nil }
        guard await approvalRelay.saved(link) != nil else {
            authorization.invalidate()
            return nil
        }
        return authorization.isAuthorized && !Task.isCancelled ? authorization : nil
    }

    /// Broadcasts a `notify` SSE frame to active streams and dispatches APNs
    /// alerts to paired devices that do not hold an open event stream.
    @discardableResult
    public func publishNotification(_ notification: NotificationFrame) async -> Int {
        let seq = broadcastEncodableSSE {
            SSENotifyFramePayload(kind: "notify", seq: $0, notification: notification)
        }
        guard let provider = apnsProvider else { return seq }
        guard !(await provider.isKeyRejected) else { return seq }

        let connectedDeviceIds = Set(sseContinuationById.values.compactMap(\.deviceId))
        let targets = deviceRegistry.pushTokens().filter { !connectedDeviceIds.contains($0.deviceId) }
        guard !targets.isEmpty else { return seq }

        let basePayload = Self.buildAPNsAlertPayload(notification: notification, seq: seq)
        let priority = notification.isBlocking ? 10 : 5
        for entry in targets {
            var payload = basePayload
            if notification.kind == "approval", notification.requestId?.isEmpty == false {
                payload["approvalPairingId"] = entry.deviceId
            }
            do {
                let request = try await provider.buildPushRequest(
                    deviceToken: entry.token,
                    payload: payload,
                    pushType: "alert",
                    priority: priority,
                    now: clock()
                )
                let (status, data) = try await apnsTransport(request)
                if (200...299).contains(status) {
                    await provider.recordSendSuccess(at: clock())
                    continue
                }
                let appleReason = Self.parseAPNsErrorReason(from: data)
                let summary = appleReason.map { "\(status) \($0)" } ?? "HTTP \(status)"
                let keyFault = status == 403 && appleReason == "InvalidProviderToken"
                await provider.recordSendFailure(reason: summary, isKeyRejected: keyFault, at: clock())
                if keyFault {
                    break
                }
                if status == 410 ||
                    (status == 400 && (appleReason == "Unregistered" || appleReason == "BadDeviceToken" || appleReason == "DeviceTokenNotForTopic")) {
                    if deviceRegistry.clearPushToken(id: entry.deviceId, rejected: entry.token) {
                        persistDevicesBestEffort()
                    }
                }
            } catch {
                await provider.recordSendFailure(
                    reason: error.localizedDescription,
                    isKeyRejected: false,
                    at: clock()
                )
            }
        }
        return seq
    }

    /// Enforces both BF-2489 security gates on `POST /api/desktop/open` and
    /// fails honestly when no desktop launch action is installed:
    /// 1. Loopback address guard (`127.0.0.1`, `::1`, `::ffff:127.0.0.1`).
    /// 2. Explicit `allowRemoteDesktopLaunch == true` setting gate so a request replayed over
    ///    `127.0.0.1` by the companion proxy is still refused when disabled.
    /// 3. Installed `onDesktopOpen` callback guard so builds without launch wiring return 501
    ///    instead of reporting `launched: true`.
    private func handleDesktopOpen(_ request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        guard Self.isLoopbackAddress(request.remoteAddress) else {
            return .error(403, "Desktop launch requires a loopback connection")
        }
        guard config.allowRemoteDesktopLaunch else {
            return .error(403, "Opening the desktop app from iOS is disabled in Mac settings")
        }
        guard let onDesktopOpen else {
            // This Mac answered, but desktop launch is not implemented here.
            // Report the unavailable feature without claiming a transport outage.
            return .error(501, "Opening the desktop app is not available on this Mac")
        }
        do {
            try await onDesktopOpen()
            desktopOpenCount += 1
            return .json(200, ["ok": true, "launched": true])
        } catch {
            return .error(500, "Failed to launch desktop application")
        }
    }

    /// Enforces `POST /api/system/shutdown`: loopback-only + JSON content-type,
    /// writes `stopped.marker`, and invokes the shutdown callback.
    private func handleSystemShutdown(_ request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        guard Self.isLoopbackAddress(request.remoteAddress) else {
            return .error(403, "Shutdown requires a loopback connection")
        }
        guard let contentType = request.headerValue(for: "Content-Type")?.lowercased(),
              contentType.contains("application/json") else {
            return .error(415, "Content-Type must be application/json")
        }

        if let dataDir = config.dataDirectory, !dataDir.isEmpty {
            let markerURL = URL(fileURLWithPath: dataDir).appendingPathComponent("stopped.marker")
            do {
                try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
                let markerPayload = "{\"stoppedAt\":\(Date().timeIntervalSince1970)}\n"
                try Data(markerPayload.utf8).write(to: markerURL, options: .atomic)
            } catch {
                // A supervisor waits on `stopped.marker`; reporting a stop that
                // never wrote the marker leaves it waiting forever.
                return .error(500, "failed_to_write_stopped_marker")
            }
            stoppedMarkerPath = markerURL.path
        }

        shutdownRequested = true
        await nativeRuntime?.shutdown()
        await onShutdown?()
        return .json(200, ["ok": true, "stopped": true])
    }

    private func handleListNativeWaits(_ request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        guard let nativeRuntime else { return .error(404, "no_route") }
        guard let botId = request.queryItems["botId"], Self.isValidIdentifier(botId),
              botId.utf8.count <= CompanionFieldLimits.waitBotId else {
            return .error(400, "botId is required")
        }
        do {
            let waits = try await nativeRuntime.listWaits(botId: botId)
            return .json(200, waits)
        } catch let error as NativeRuntimeServicesError {
            return nativeRuntimeErrorResponse(error)
        } catch {
            return .error(500, "failed_to_list_waits")
        }
    }

    private func handleCreateNativeWait(_ request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        guard let nativeRuntime else { return .error(404, "no_route") }
        guard let contentType = request.headerValue(for: "Content-Type")?.lowercased(), contentType.contains("application/json") else {
            return .error(415, "Content-Type must be application/json")
        }
        guard let body = request.body,
              let payload = try? JSONDecoder().decode(NativeWaitCreatePayload.self, from: body) else {
            return .error(400, "invalid_wait_payload")
        }
        guard Self.isValidIdentifier(payload.botId), payload.botId.utf8.count <= CompanionFieldLimits.waitBotId else {
            return .error(400, "invalid_bot_id")
        }
        guard Self.isValidIdentifier(payload.threadId), payload.threadId.utf8.count <= CompanionFieldLimits.waitThreadId else {
            return .error(400, "invalid_thread_id")
        }
        guard !payload.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              payload.prompt.utf8.count <= CompanionFieldLimits.waitPrompt else {
            return .error(400, "invalid_prompt")
        }
        if let timeout = payload.timeoutSeconds, !timeout.isFinite || timeout <= 0 {
            return .error(400, "invalid_timeout")
        }
        let predicate: NativeEventWaitPredicate
        switch payload.predicate.kind {
        case "fileExists":
            guard let path = payload.predicate.relativePath, path.utf8.count <= CompanionFieldLimits.waitPath else {
                return .error(400, "invalid_file_path")
            }
            predicate = .fileExists(relativePath: path)
        case "processFinished":
            guard let pid = payload.predicate.pid, let startTime = payload.predicate.startTime,
                  pid > 0, startTime.isFinite, startTime > 0 else {
                return .error(400, "invalid_process_identity")
            }
            predicate = .processFinished(pid: pid, startTime: startTime)
        case "botIdle":
            predicate = .botIdle
        default:
            return .error(400, "unsupported_wait_predicate")
        }
        do {
            let wait = try await nativeRuntime.registerWait(
                botId: payload.botId,
                threadId: payload.threadId,
                prompt: payload.prompt,
                predicate: predicate,
                timeout: payload.timeoutSeconds
            )
            return .json(201, wait)
        } catch let error as NativeRuntimeServicesError {
            return nativeRuntimeErrorResponse(error)
        } catch let error as NativeEventWaitError {
            return .error(400, error.localizedDescription)
        } catch {
            return .error(500, "failed_to_register_wait")
        }
    }

    private func handleCancelNativeWait(id: String) async -> CompanionHTTPResponse {
        guard let nativeRuntime else { return .error(404, "no_route") }
        do {
            let wait = try await nativeRuntime.cancelWait(id: id)
            return .json(200, wait)
        } catch let error as NativeRuntimeServicesError {
            return nativeRuntimeErrorResponse(error)
        } catch {
            return .error(500, "failed_to_cancel_wait")
        }
    }

    private func nativeRuntimeErrorResponse(_ error: NativeRuntimeServicesError) -> CompanionHTTPResponse {
        switch error {
        case .inactive, .stopped:
            return .error(503, "native_runtime_unavailable")
        case .unknownBot(_), .threadNotOwned(_), .unknownWait(_):
            return .error(404, error.localizedDescription)
        case .waitAlreadyDispatched(_):
            return .error(409, error.localizedDescription)
        }
    }

    private func matchNativeWaitDeleteRoute(path: String) -> String? {
        let prefix = "/api/waits/"
        guard path.hasPrefix(prefix) else { return nil }
        let id = String(path.dropFirst(prefix.count))
        guard Self.isValidIdentifier(id), id.utf8.count <= CompanionFieldLimits.waitIdentifier else { return nil }
        return id
    }

    // MARK: - Native Phone Chat

    private enum NativeChatRoute {
        case sendBot(String, task: String?)
        case sendTextFile(String)
        case sendRoom(String)
        case stopBot(String)
        case stopRoom(String)

        var detachedThreadID: String? {
            if case .sendBot(_, let task) = self { return task }
            return nil
        }
    }

    private enum NativeChatBodyFailure: Error {
        case unsupportedFields
        case invalidThreadID
    }

    private struct NativeChatBodyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }

        static let threadID = Self(stringValue: "threadId")
        static let text = Self(stringValue: "text")
        static let textFileBase64 = Self(stringValue: "textFileBase64")
        static let requestID = Self(stringValue: "idempotencyKey")
        static let pinnedMessageID = Self(stringValue: "pinnedMessageId")
        static let expectedPinnedMessageID = Self(stringValue: "expectedPinnedMessageId")

        static func decodeFields(_ decoder: Decoder, allowing keys: Self...) throws -> KeyedDecodingContainer<Self> {
            let fields = try decoder.container(keyedBy: Self.self)
            guard Set(fields.allKeys.map(\.stringValue)).isSubset(of: keys.map(\.stringValue)) else {
                throw NativeChatBodyFailure.unsupportedFields
            }
            return fields
        }
    }

    private struct NativeReadBody: Decodable {
        let threadID: String
        init(from decoder: Decoder) throws {
            let fields = try NativeChatBodyKey.decodeFields(decoder, allowing: .threadID)
            threadID = try fields.decode(String.self, forKey: .threadID)
        }
    }

    private struct NativeMessagePinBody: Decodable {
        let threadID: String
        let pinnedMessageId: String?
        let expectedPinnedMessageId: String?

        init(from decoder: Decoder) throws {
            let fields = try NativeChatBodyKey.decodeFields(decoder, allowing: .threadID, .pinnedMessageID, .expectedPinnedMessageID)
            threadID = try fields.decode(String.self, forKey: .threadID)
            pinnedMessageId = try fields.decode(String?.self, forKey: .pinnedMessageID)
            expectedPinnedMessageId = try fields.decode(String?.self, forKey: .expectedPinnedMessageID)
        }
    }

    private struct NativeChatSendBody: Decodable {
        let threadID: String?
        let text: String
        let requestID: String

        init(from decoder: Decoder) throws {
            let fields = try NativeChatBodyKey.decodeFields(decoder, allowing: .threadID, .text, .requestID)
            threadID = try? fields.decode(String.self, forKey: .threadID)
            if threadID == nil, fields.contains(.threadID) { throw NativeChatBodyFailure.invalidThreadID }
            guard let text = try? fields.decode(String.self, forKey: .text),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  text.utf8.count <= CompanionFieldLimits.messageContent,
                  !text.utf8.contains(0) else { throw NativeCompanionChat.Failure.invalidPrompt }
            guard let requestID = try? fields.decode(String.self, forKey: .requestID),
                  NativeCompanionServer.isValidPairedRequestID(requestID) else {
                throw NativeCompanionChat.Failure.invalidRequestID
            }
            self.text = text
            self.requestID = requestID
        }
    }

    private struct NativeTextFileBody: Decodable {
        let threadID: String
        let text: String
        let requestID: String
        let file: NativePairedTextFile

        init(from decoder: Decoder) throws {
            let fields = try NativeChatBodyKey.decodeFields(
                decoder, allowing: .threadID, .text, .requestID, .textFileBase64
            )
            threadID = try fields.decode(String.self, forKey: .threadID)
            text = try fields.decode(String.self, forKey: .text)
            requestID = try fields.decode(String.self, forKey: .requestID)
            let encoded = try fields.decode(String.self, forKey: .textFileBase64)
            guard NativeCompanionServer.isValidPairedChatIdentifier(threadID),
                  NativeCompanionServer.isValidPairedRequestID(requestID),
                  ConversationImage.isRouteID(threadID), ConversationImage.isRouteID(requestID),
                  text.utf8.count <= NativePairedTextFile.maxCaptionBytes,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.utf8.contains(0), !text.contains("<attached-"),
                  encoded.utf8.count <= 4 * ((NativePairedTextFile.maxBytes + 2) / 3),
                  let data = Data(base64Encoded: encoded),
                  data.base64EncodedString().utf8.elementsEqual(encoded.utf8),
                  let file = NativePairedTextFile(data: data)
            else { throw NativeCompanionChat.Failure.invalidPrompt }
            self.file = file
        }
    }

    private struct NativeTextFileReceipt: Encodable {
        let ok = true
        let threadId: String
        let messageId: String
        let textFileBytes: Int
    }

    private struct NativeChatStopBody: Decodable {
        let threadID: String

        init(from decoder: Decoder) throws {
            let fields = try NativeChatBodyKey.decodeFields(decoder, allowing: .threadID)
            guard let threadID = try? fields.decode(String.self, forKey: .threadID) else {
                throw NativeChatBodyFailure.invalidThreadID
            }
            self.threadID = threadID
        }
    }

    private func matchNativeChatRoute(_ path: String) -> NativeChatRoute? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5 || parts.count == 7, parts[0].isEmpty,
              parts[1] == "api", Self.isValidPairedChatIdentifier(String(parts[3])) else { return nil }
        let id = String(parts[3])
        if parts.count == 7 {
            guard parts[2] == "bots", parts[4] == "threads", parts[6] == "messages",
                  Self.isValidPairedChatIdentifier(String(parts[5])) else { return nil }
            return .sendBot(id, task: String(parts[5]))
        }
        switch (parts[2], parts[4]) {
        case ("bots", "messages"): return .sendBot(id, task: nil)
        case ("bots", "send-text-file"): return .sendTextFile(id)
        case ("groups", "messages"): return .sendRoom(id)
        case ("bots", "interrupt"): return .stopBot(id)
        case ("groups", "interrupt"): return .stopRoom(id)
        default: return nil
        }
    }

    private enum ChatRouteFailure: Error {
        case missingConversation
        case threadMismatch
    }

    private static func isValidPairedChatIdentifier(_ id: String) -> Bool {
        id.utf8.count <= CompanionFieldLimits.waitIdentifier && Self.isValidIdentifier(id)
    }

    private static func isValidPairedRequestID(_ id: String) -> Bool {
        (1...200).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
        }
    }

    private func handleNativeChatRoute(
        _ route: NativeChatRoute, request: CompanionHTTPRequest, deviceID: String, broker: NativeCompanionChat,
        acceptedByListener generation: UInt64?
    ) async -> CompanionHTTPResponse {
        guard let data = request.body else { return .error(400, "A JSON object is required.") }
        do {
            let decoder = JSONDecoder()
            let threadID: String
            let sendBody: NativeChatSendBody?
            let stopDestination: NativeCompanionChat.Destination?
            switch route {
            case .sendTextFile:
                guard generation == nil || generation == activeListenerGeneration,
                      request.queryItems.isEmpty, data.count <= 245_760,
                      request.headerValue(for: "transfer-encoding") == nil,
                      let contentType = request.headerValue(for: "content-type"),
                      ChatAttachments.normalizeMIME(contentType) == "application/json"
                else { return .error(400, "A bounded text file message is required.") }
                let body = try decoder.decode(NativeTextFileBody.self, from: data)
                let authorization = actionAuthorization(for: deviceID)
                let destination = try await nativeChatDestination(route, threadID: body.threadID)
                guard authorization.isAuthorized, approvalAuthorizations[deviceID] === authorization,
                      authenticatedDevice(request)?.id == deviceID,
                      generation == nil || generation == activeListenerGeneration else {
                    return .error(401, "Pair this device again.")
                }
                let receipt = try await broker.submit(
                    destination, text: body.text, requestID: body.requestID, deviceID: deviceID,
                    authorization: authorization,
                    textFile: .init(file: body.file, listener: fileListenerAuthorization)
                )
                guard authorization.isAuthorized, approvalAuthorizations[deviceID] === authorization,
                      authenticatedDevice(request)?.id == deviceID,
                      generation == nil || generation == activeListenerGeneration else {
                    return .error(401, "Pair this device again.")
                }
                return .json(200, NativeTextFileReceipt(
                    threadId: receipt.threadId, messageId: receipt.messageId, textFileBytes: body.file.data.count
                ))
            case .sendBot, .sendRoom:
                let body = try decoder.decode(NativeChatSendBody.self, from: data)
                guard let selectedThreadID = body.threadID ?? route.detachedThreadID else {
                    throw NativeChatBodyFailure.invalidThreadID
                }
                threadID = selectedThreadID
                sendBody = body
                stopDestination = nil
            case .stopBot(let id), .stopRoom(let id):
                threadID = try decoder.decode(NativeChatStopBody.self, from: data).threadID
                sendBody = nil
                if case .stopBot = route { stopDestination = .bot(id: id, threadId: threadID) }
                else { stopDestination = .room(id: id, threadId: threadID) }
            }
            guard Self.isValidPairedChatIdentifier(threadID) else {
                throw NativeChatBodyFailure.invalidThreadID
            }

            // Pin Stop to the turn seen before the ownership lookups suspend.
            let stopTarget: NativeCompanionChat.StopTarget?
            if let stopDestination {
                stopTarget = await broker.stopTarget(for: stopDestination)
            } else {
                stopTarget = nil
            }
            let destination = try await nativeChatDestination(route, threadID: threadID)
            guard authenticatedDevice(request)?.id == deviceID else {
                return .error(401, "pair this device from Phone settings in BotFleet on your computer")
            }
            if let sendBody {
                let receipt = try await broker.submit(
                    destination, text: sendBody.text, requestID: sendBody.requestID, deviceID: deviceID,
                    authorization: actionAuthorization(for: deviceID)
                )
                return .json(202, ["threadId": receipt.threadId, "messageId": receipt.messageId])
            }
            guard let stopTarget, await broker.interrupt(destination, target: stopTarget) else {
                return .error(409, "There is no active turn in this conversation.")
            }
            return .json(200, ["ok": true, "stopped": true])
        } catch NativeChatBodyFailure.unsupportedFields {
            return .error(400, "Native chat does not support those message options.")
        } catch NativeChatBodyFailure.invalidThreadID {
            return .error(400, "A valid conversation ID is required.")
        } catch is DecodingError {
            return .error(400, "A JSON object is required.")
        } catch ChatRouteFailure.missingConversation, NativeCompanionChat.Failure.missingConversation {
            return .error(404, "No such conversation.")
        } catch ChatRouteFailure.threadMismatch {
            return .error(409, "This conversation changed. Reload and try again.")
        } catch NativeCompanionChat.Failure.invalidPrompt {
            return .error(400, "A valid message is required.")
        } catch NativeCompanionChat.Failure.invalidRequestID {
            return .error(400, "A valid idempotency key is required.")
        } catch NativeCompanionChat.Failure.fileNotAccepted {
            return .error(409, "The Mac could not save this file.\u{00A0} Your message was not sent.")
        } catch NativeCompanionChat.Failure.busy {
            return .error(409, "This conversation is already working.")
        } catch NativeCompanionChat.Failure.conflict {
            return .error(409, "This idempotency key was already used for a different message.")
        } catch NativeCompanionChat.Failure.unavailable {
            return .error(503, "This conversation is unavailable on the Mac.")
        } catch {
            return .error(500, "Native chat could not complete the request.")
        }
    }

    private func nativeChatDestination(
        _ route: NativeChatRoute, threadID: String
    ) async throws -> NativeCompanionChat.Destination {
        switch route {
        case .sendTextFile(let id):
            let bot = try await nativeChatBot(id)
            guard bot.threadId.utf8.elementsEqual(threadID.utf8) else { throw ChatRouteFailure.threadMismatch }
            return try await ownedBotChat(id: id, threadID: threadID)
        case .sendBot(let id, let task):
            let bot = try await nativeChatBot(id)
            if let task {
                guard !task.utf8.elementsEqual(bot.threadId.utf8), task.utf8.elementsEqual(threadID.utf8) else {
                    throw ChatRouteFailure.threadMismatch
                }
            } else if !bot.threadId.utf8.elementsEqual(threadID.utf8) {
                throw ChatRouteFailure.threadMismatch
            }
            return try await ownedBotChat(id: id, threadID: threadID)
        case .stopBot(let id):
            _ = try await nativeChatBot(id)
            return try await ownedBotChat(id: id, threadID: threadID)
        case .sendRoom(let id), .stopRoom(let id):
            let room = try await nativeChatRoom(id)
            guard room.threadId.utf8.elementsEqual(threadID.utf8) else { throw ChatRouteFailure.threadMismatch }
            guard let thread = try await database.loadThread(id: threadID),
                  thread.id.utf8.elementsEqual(threadID.utf8), thread.botId == nil else {
                throw ChatRouteFailure.missingConversation
            }
            return .room(id: id, threadId: threadID)
        }
    }

    private func ownedBotChat(id: String, threadID: String) async throws -> NativeCompanionChat.Destination {
        guard let thread = try await database.loadThread(id: threadID),
              thread.id.utf8.elementsEqual(threadID.utf8),
              thread.botId?.utf8.elementsEqual(id.utf8) == true else {
            throw ChatRouteFailure.missingConversation
        }
        return .bot(id: id, threadId: threadID)
    }

    private func nativeChatBot(_ id: String) async throws -> Bot {
        guard let record = try await database.loadBot(id: id), record.id.utf8.elementsEqual(id.utf8),
              let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)),
              bot.id.utf8.elementsEqual(id.utf8),
              record.threadId == nil || record.threadId?.utf8.elementsEqual(bot.threadId.utf8) == true else {
            throw ChatRouteFailure.missingConversation
        }
        return bot
    }

    private func nativeChatRoom(_ id: String) async throws -> Room {
        guard let room = try await database.loadNativeRoom(id: id), room.id.utf8.elementsEqual(id.utf8) else {
            throw ChatRouteFailure.missingConversation
        }
        return room
    }

    private static func projectPairedBusy(_ active: [NativeCompanionChat.Destination], into fleet: inout Fleet) {
        // Busy is per conversation: only a turn on the bot's main thread
        // marks the bot busy, because the phone reads that flag against the
        // main conversation.  A task-thread turn must not block sends to
        // the main conversation the broker would admit.
        let workingBots = Set(active.compactMap { destination -> String? in
            guard case .bot(let id, let threadId) = destination else { return nil }
            return "\(id)\u{0}\(threadId)"
        })
        for index in fleet.bots.indices
        where workingBots.contains("\(fleet.bots[index].id)\u{0}\(fleet.bots[index].threadId)") {
            fleet.bots[index].busy = true
        }
        for index in fleet.groups.indices {
            let room = fleet.groups[index]
            if active.contains(.room(id: room.id, threadId: room.threadId)) {
                fleet.groups[index].working = true
            }
        }
    }

    private func broadcastNativeChatEvent(_ event: NativeCompanionChat.Event) async {
        switch event {
        case .profile(let profile):
            broadcastNativeChatPayload(RuntimeEvent(
                type: RuntimeEvent.nativeBotProfileChanged, threadId: profile.threadId, nativeBotProfile: profile
            ), kind: "runtime", key: "event")
        case .roomSettings(let update):
            // A turn frame may already have projected a more recent edit.
            guard let nativeChat, var room = try? await nativeChatRoom(update.id),
                  room.threadId.utf8.elementsEqual(update.threadId.utf8) else { return }
            room.working = await nativeChat.activeDestinations().contains(.room(id: room.id, threadId: room.threadId))
            broadcastNativeChatPayload(room, kind: "group", key: "group")
        case .interaction(let frame):
            await broadcastInteraction(frame)
        case .windowInteraction(let frame, let audience):
            await broadcastInteraction(frame, windowAudience: audience)
        case .foregroundTerminal(let destination, let ending):
            // A replacement already captured by either owner has its own lifecycle.
            guard let nativeChat, await !nativeChat.activeDestinations().contains(destination) else { return }
            let event = RuntimeEvent(type: ending.rawValue, threadId: destination.threadId)
            broadcastNativeChatPayload(event, kind: "runtime", key: "event")
        case .busy(.bot(let id, _), _):
            guard let nativeChat else { return }
            let active = await nativeChat.activeDestinations()
            guard var bot = try? await nativeChatBot(id) else { return }
            // The bot DTO already carries its task list; a busy transition
            // does not re-read every owned thread to rebuild it.  The full
            // list is refreshed by the fleet snapshot, not by turn events.
            bot.messages = nil
            bot.hasMore = nil
            let main = try? await database.loadThread(id: bot.threadId)
            bot.supportsScopedMessagePins = main?.id.utf8.elementsEqual(bot.threadId.utf8) == true
                && main?.botId?.utf8.elementsEqual(bot.id.utf8) == true
                && NativeDesktopFleetSource.supportsBotMessagePins(bot)
            bot.busy = active.contains { destination in
                guard case .bot(let activeID, let activeThreadId) = destination else { return false }
                return activeID.utf8.elementsEqual(id.utf8)
                    && activeThreadId.utf8.elementsEqual(bot.threadId.utf8)
            }
            broadcastNativeChatPayload(bot, kind: "bot", key: "bot")
        case .busy(.room(let id, let threadID), _):
            guard var room = try? await nativeChatRoom(id), room.threadId.utf8.elementsEqual(threadID.utf8),
                  let nativeChat else { return }
            room.working = await nativeChat.activeDestinations().contains(.room(id: id, threadId: threadID))
            if !room.isWorking { room.busyBotId = nil }
            room.messages = nil
            room.hasMore = nil
            broadcastNativeChatPayload(room, kind: "group", key: "group")
        case .frame(.room(let update)):
            guard var room = try? await nativeChatRoom(update.id),
                  room.threadId.utf8.elementsEqual(update.threadId.utf8) else { return }
            room.working = update.isWorking
            room.busyBotId = update.busyBotId
            room.messages = nil
            room.hasMore = nil
            broadcastNativeChatPayload(room, kind: "group", key: "group")
        case .frame(.message(let threadID, let message)):
            broadcastPairedChatMessage(message, kind: "message", threadID: threadID)
        case .frame(.messagePatch(let threadID, let message)):
            broadcastPairedChatMessage(message, kind: "message.patch", threadID: threadID)
        case .frame(.runtime(let event)):
            if let projected = redactNativeChatRuntimeEvent(event) {
                broadcastNativeChatPayload(projected, kind: "runtime", key: "event")
            }
        case .frame:
            break
        }
    }

    private func broadcastInteraction(
        _ frame: Frame, windowAudience: NativeWindowApprovalAccess.Audience? = nil
    ) async {
        // Only the broker may mint interactive cards from provider requests.
        switch frame {
        case .message(let threadID, let message), .messagePatch(let threadID, let message):
            guard message.kind == .options, let card = message.card, let requestID = card.requestId,
                  message.id.utf8.elementsEqual("native-approval-\(requestID)".utf8) else { return }
            let generation = approvalDeliveryGeneration
            if card.isPending {
                guard await interactionIsPending(message, threadID: threadID, generation: generation, windowAudience: windowAudience) else { return }
            }
            let kind = card.isPending ? "message" : "message.patch"
            broadcastNativeChatPayload(message, kind: kind, key: "message", threadID: threadID, audience: windowAudience)
            if card.isPending {
                Task { [weak self] in
                    await self?.notifyInteraction(message, threadID: threadID, generation: generation, windowAudience: windowAudience)
                }
            }
        default:
            break
        }
    }

    private func broadcastPairedChatMessage(_ message: Message, kind: String, threadID: String) {
        guard message.kind == .text else { return }
        // Only the fields of a plain chat line cross the paired stream.
        // Persisted read surfaces are outside this projection.
        var line = Message(id: message.id, role: message.role, kind: .text, at: message.at)
        line.text = message.role == .user ? message.text : message.text.map(Redact.redactSecretsInText)
        if var sender = message.from {
            sender.name = Redact.redactSecretsInText(sender.name)
            line.from = sender
        }
        broadcastNativeChatPayload(line, kind: kind, key: "message", threadID: threadID)
    }

    private func redactNativeChatRuntimeEvent(_ event: RuntimeEvent) -> RuntimeEvent? {
        let threadKey = Data(event.threadId.utf8)
        switch event.type {
        case "turn.completed", "turn.failed", "turn.aborted":
            nativeChatDeltaTails.removeValue(forKey: threadKey)
            return RuntimeEvent(type: event.type, threadId: event.threadId)
        case "content.delta":
            guard let delta = event.delta, let kind = event.streamKind,
                  ["assistant_text", "reasoning_text"].contains(kind) else { return nil }
            let tail = nativeChatDeltaTails[threadKey]?[kind] ?? ""
            let joined = tail + delta
            nativeChatDeltaTails[threadKey, default: [:]][kind] = String(
                decoding: joined.utf16.suffix(Self.nativeChatDeltaTailLength), as: UTF16.self
            )
            let redactedTail = Redact.redactSecretsInText(tail)
            let redactedJoined = Redact.redactSecretsInText(joined)
            // A match starting in a preceding delta cannot overwrite its
            // visible prefix. The settled message carries the masked value.
            guard redactedJoined.utf16.starts(with: redactedTail.utf16) else { return nil }
            let projected = String(decoding: redactedJoined.utf16.dropFirst(redactedTail.utf16.count), as: UTF16.self)
            return RuntimeEvent(type: event.type, threadId: event.threadId, delta: projected, streamKind: kind)
        default:
            return nil
        }
    }

    private func broadcastNativeChatPayload<T: Encodable>(
        _ payload: T, kind: String, key: String, threadID: String? = nil,
        audience: NativeWindowApprovalAccess.Audience? = nil
    ) {
        broadcastEncodableSSE(audience: audience) {
            NativeChatFramePayload(kind: kind, seq: $0, threadId: threadID, key: key, payload: payload)
        }
    }

    // MARK: - Thread Sub-Routes

    private struct MessageAttachmentRoute {
        let threadId: String
        let messageId: String
        let filename: String
    }

    private static func messageAttachmentRoute(_ request: CompanionHTTPRequest) -> MessageAttachmentRoute? {
        guard request.method == "GET", request.path.hasPrefix("/api/threads/"),
              request.queryItems.isEmpty, request.body == nil else { return nil }
        let parts = request.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 8, parts[3].utf8.count <= 256, parts[4] == "messages",
              parts[5].utf8.count <= 256, parts[6] == "attachments" else { return nil }
        let threadId = String(parts[3]), messageId = String(parts[5]), filename = String(parts[7])
        guard ConversationImage.isRouteID(threadId), ConversationImage.isRouteID(messageId),
              ConversationAttachment.mime(for: filename) != nil else { return nil }
        return MessageAttachmentRoute(threadId: threadId, messageId: messageId, filename: filename)
    }

    private func handleMessageAttachment(
        _ attachment: MessageAttachmentRoute, request: CompanionHTTPRequest, deviceID: String, acceptedByListener generation: UInt64?
    ) async -> CompanionHTTPResponse {
        let file = try? await database.messageAttachment(
            threadId: attachment.threadId, messageId: attachment.messageId, filename: attachment.filename
        )
        guard !Task.isCancelled, generation == nil || generation == activeListenerGeneration else {
            return .error(404, "no_route")
        }
        guard authenticatedDevice(request)?.id.utf8.elementsEqual(deviceID.utf8) == true else {
            return .error(401, "pair this device from Phone settings in BotFleet on your computer")
        }
        guard let file else { return .error(404, "no such attachment") }
        var headers = Self.privateResponseHeaders
        headers["Content-Type"] = file.mime
        headers["Content-Length"] = String(file.data.count)
        headers["Content-Disposition"] = "attachment; filename=\"\(attachment.filename)\""
        headers["X-Content-Type-Options"] = "nosniff"
        return CompanionHTTPResponse(statusCode: 200, headers: headers, body: file.data)
    }

    private func actionAuthorization(for deviceID: String) -> NativeApprovalAuthorization {
        if let current = approvalAuthorizations[deviceID] { return current }
        let gate = NativeApprovalAuthorization()
        approvalAuthorizations[deviceID] = gate
        return gate
    }

    private func handleApprovalResponse(threadID: String, request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        guard let nativeChat else { return .error(404, "no_route") }
        guard let device = authenticatedDevice(request) else { return .error(401, "Pair this device again.") }
        guard let bytes = request.body, bytes.count <= 16_384,
              let fields = try? JSONDecoder().decode([String: String].self, from: bytes),
              let id = fields["requestId"], UUID(uuidString: id) != nil,
              let behavior = fields["behavior"] else {
            return .error(400, "A request ID and a response are required.")
        }
        let gate = actionAuthorization(for: device.id)
        let windowGate = await currentWindowAuthorization(for: device.id)
        let accepted: Bool
        let outcome: String
        switch behavior {
        case "allow", "deny":
            guard fields.count == 2 else {
                return .error(400, "An approval takes only its request ID and decision.")
            }
            accepted = await nativeChat.respondToApproval(
                threadId: threadID, requestId: id, allow: behavior == "allow", authorization: gate, windowAuthorization: windowGate
            )
            outcome = behavior == "allow" ? "allowed-once" : "rejected"
        case "answer":
            guard fields.count == 3, let choice = fields["message"],
                  (1...NativeInteractiveApprovalBroker.Question.maximumChoiceBytes).contains(choice.utf8.count)
            else { return .error(400, "Choose one of the offered answers.") }
            accepted = await nativeChat.respondToQuestion(
                threadId: threadID, requestId: id, answer: choice, authorization: gate, windowAuthorization: windowGate
            )
            outcome = "answered"
        default:
            return .error(400, "Choose Allow, Deny or a listed answer.")
        }
        guard authenticatedDevice(request)?.id == device.id, gate.isAuthorized else {
            return .error(401, "Pair this device again.")
        }
        guard accepted else { return .error(409, "That request could not accept this answer.") }
        struct Receipt: Encodable {
            let ok: Bool
            let outcome: String
        }
        return .json(200, Receipt(ok: true, outcome: outcome))
    }

    private func windowScopedApprovalMessages(
        for deviceID: String, threadKey: Data? = nil
    ) async -> (messages: [Data: [Message]], authorization: NativeApprovalAuthorization?) {
        if let nativeChat, let gate = await currentWindowAuthorization(for: deviceID) {
            let snapshot = await nativeChat.approvalSnapshot(windowAuthorization: gate)
            if gate.isAuthorized {
                // Ordinary approvals survive link revocation, including when
                // another thread in the same snapshot contains a window card.
                let needsGrant = threadKey.map(snapshot.windowThreadIDs.contains) ?? !snapshot.windowThreadIDs.isEmpty
                return (snapshot.messages, needsGrant ? gate : nil)
            }
        }
        return (await approvalMessages(), nil)
    }

    private func approvalMessages(includeAnyWindow: Bool = false) async -> [Data: [Message]] {
        guard let nativeChat else { return [:] }
        if includeAnyWindow { return await nativeChat.approvalSnapshot(includeAnyWindow: true).messages }
        let snapshot = await nativeChat.approvalSnapshot()
        if let latest = latestApprovalSnapshot, latest.revision > snapshot.revision {
            return latest.messages
        }
        latestApprovalSnapshot = (snapshot.messages, snapshot.revision)
        return snapshot.messages
    }

    // Keep the database page intact so that the oldest persisted row remains a
    // valid paging cursor. Only the broker supplies these bounded live rows.
    private static func includingApprovals(_ rows: [Message], _ cards: [Message]) -> [Message] {
        guard !cards.isEmpty else { return rows }
        let storedIDs = Set(rows.map { Data($0.id.utf8) })
        let additions = cards.filter { !storedIDs.contains(Data($0.id.utf8)) }
        return (rows + additions).sorted { $0.at < $1.at }
    }

    private static func projectApprovals(_ cards: [Data: [Message]], into fleet: inout Fleet) {
        guard !cards.isEmpty else { return }
        for index in fleet.bots.indices {
            var bot = fleet.bots[index]
            if let current = cards[Data(bot.threadId.utf8)] {
                bot.messages = includingApprovals(bot.messages ?? [], current)
            }
            if var tasks = bot.tasks {
                for task in tasks.indices where tasks[task].archivedAt == nil {
                    guard let latest = cards[Data(tasks[task].threadId.utf8)]?.max(by: { $0.at < $1.at }),
                          latest.at >= (tasks[task].lastMessage?.at ?? 0) else { continue }
                    tasks[task].lastMessage = latest
                }
                bot.tasks = tasks
            }
            fleet.bots[index] = bot
        }
    }

    private enum ThreadRoute {
        case respond(String)
        case getThread(String)
        case getThreadMessages(String)
        case exportThread(String)
        case postMessage(String)
        case interruptThread(String)
    }

    private func matchThreadRoute(method: String, path: String) -> ThreadRoute? {
        let prefix = "/api/threads/"
        guard path.hasPrefix(prefix) else { return nil }
        let remainder = String(path.dropFirst(prefix.count))
        let segments = remainder.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let threadId = segments.first, Self.isValidIdentifier(threadId) else {
            return nil
        }

        if segments.count == 1 && method == "GET" {
            return .getThread(threadId)
        }
        if segments.count == 2 && segments[1] == "messages" {
            if method == "GET" { return .getThreadMessages(threadId) }
            if method == "POST" { return .postMessage(threadId) }
        }
        if segments.count == 2 && segments[1] == "export" && method == "GET" {
            return .exportThread(threadId)
        }
        if segments.count == 2 && segments[1] == "interrupt" && method == "POST" {
            return .interruptThread(threadId)
        }
        if segments.count == 2 && segments[1] == "respond" && method == "POST", nativeChat != nil {
            return .respond(threadId)
        }
        return nil
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
        }
    }

    private func handleThreadMessagePage(
        threadId: String, request: CompanionHTTPRequest
    ) async -> CompanionHTTPResponse {
        guard let device = authenticatedDevice(request) else { return .error(401, "Pair this device again.") }
        let rawLimit = request.queryItems["limit"] ?? "50"
        guard rawLimit.utf8.count <= 3, rawLimit.utf8.allSatisfy({ (48...57).contains($0) }),
              let limit = Int(rawLimit), limit <= 200 else {
            return .error(400, "limit must be a whole number from 0 to 200")
        }
        let before = request.queryItems["before"].flatMap { $0.isEmpty ? nil : $0 }
        let around = request.queryItems["around"].flatMap { $0.isEmpty ? nil : $0 }
        guard [before, around].compactMap({ $0 }).allSatisfy({
            $0.utf8.count <= CompanionFieldLimits.messageId && !$0.utf8.contains(0)
        }) else {
            return .error(400, "Invalid message cursor")
        }
        guard before == nil || around == nil else {
            return .error(400, "before and around cannot be combined")
        }
        let threadKey = Data(threadId.utf8)
        var focusOnCard = false
        if let around, around.hasPrefix("native-approval-") {
            focusOnCard = await windowScopedApprovalMessages(for: device.id).messages[threadKey]?.contains {
                $0.id.utf8.elementsEqual(around.utf8)
            } == true
        }
        let position = before.map(DatabaseService.MessagePagePosition.before)
            ?? (focusOnCard ? nil : around.map(DatabaseService.MessagePagePosition.around))
            ?? .latest
        do {
            switch try await database.loadCompanionMessagePage(forThread: threadId, limit: limit, position: position) {
            case .noConversation:
                return .error(404, "no such conversation")
            case .noMessage:
                return .error(404, "no such message")
            case .page(let page):
                var messages = page.messages.compactMap(NativeDesktopFleetSource.message(from:))
                var windowAuthorization: NativeApprovalAuthorization?
                if limit > 0, before == nil, around == nil || focusOnCard {
                    let snapshot = await windowScopedApprovalMessages(for: device.id, threadKey: threadKey)
                    let cards = snapshot.messages[threadKey] ?? []
                    if let around, !cards.contains(where: { $0.id.utf8.elementsEqual(around.utf8) }) {
                        return .error(404, "no such message")
                    }
                    messages = Self.includingApprovals(messages, cards)
                    windowAuthorization = snapshot.authorization
                }
                guard authenticatedDevice(request)?.id == device.id else { return .error(401, "Pair this device again.") }
                return .json(200, ThreadPage(messages: messages, hasMore: page.hasMore))
                    .requiringWindowAuthorization(windowAuthorization)
            }
        } catch {
            return .error(500, "failed_to_load_thread")
        }
    }

    private func handleThreadExport(threadId: String, request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        do {
            let format = NativeConversationTranscriptExport.Format(rawValue: request.queryItems["format"] ?? "markdown")
            let snapshot = try await database.companionTranscriptExportSnapshot(
                threadId: threadId, includeMessages: format != nil
            )
            guard isAuthenticated(request) else {
                return .error(401, "pair this device from Phone settings in BotFleet on your computer")
            }
            guard let snapshot else { return .error(404, "no such conversation") }
            guard let format else { return .error(400, "format must be markdown or json") }

            let file = try await NativeConversationTranscriptExport.render(
                snapshot: snapshot, threadId: threadId, format: format
            )
            guard isAuthenticated(request) else {
                return .error(401, "pair this device from Phone settings in BotFleet on your computer")
            }
            var headers = Self.privateResponseHeaders
            headers["Content-Type"] = file.contentType
            headers["Content-Disposition"] = "attachment; filename=\"\(file.filename)\""
            return CompanionHTTPResponse(statusCode: 200, headers: headers, body: file.data)
        } catch {
            return .error(500, "failed_to_export_thread")
        }
    }

    private func handleThreadRoute(_ route: ThreadRoute, request: CompanionHTTPRequest) async -> CompanionHTTPResponse {
        switch route {
        case .respond(let threadID):
            return await handleApprovalResponse(threadID: threadID, request: request)
        case .exportThread(let threadId):
            return await handleThreadExport(threadId: threadId, request: request)

        case .getThreadMessages(let threadId) where
            request.queryItems["limit"] != nil || request.queryItems["before"] != nil || request.queryItems["around"] != nil:
            return await handleThreadMessagePage(threadId: threadId, request: request)

        case .getThread(let threadId), .getThreadMessages(let threadId):
            // The unqueried legacy DTO also reads standalone legacy threads.
            do {
                let messages = try await database.loadMessages(forThread: threadId)
                struct ThreadMessageDTO: Encodable {
                    let id: String
                    let threadId: String
                    let role: String
                    let kind: String
                    let content: String
                    let createdAt: Double
                }
                struct ThreadEnvelope: Encodable {
                    let id: String
                    let messages: [ThreadMessageDTO]
                }
                let dtos = messages.map {
                    ThreadMessageDTO(
                        id: $0.id,
                        threadId: $0.threadId,
                        role: $0.role,
                        kind: $0.kind,
                        content: $0.content,
                        createdAt: $0.createdAt
                    )
                }
                return .json(200, ThreadEnvelope(id: threadId, messages: dtos))
            } catch {
                return .error(500, "failed_to_load_thread")
            }

        case .postMessage(let threadId):
            guard nativeChat == nil else { return .error(403, "Use the bot or room Send action for this conversation.") }
            struct PostMessagePayload: Decodable {
                let id: String?
                let role: String?
                let kind: String?
                let content: String
                let title: String?
            }
            guard let body = request.body,
                  let payload = try? JSONDecoder().decode(PostMessagePayload.self, from: body),
                  !payload.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .error(400, "content is required")
            }
            // Every field is bounded before it can reach SQLite or the FTS index.
            if let id = payload.id, id.utf8.count > CompanionFieldLimits.messageId {
                return .error(400, "id_too_long")
            }
            if let role = payload.role, role.utf8.count > CompanionFieldLimits.messageRole {
                return .error(400, "role_too_long")
            }
            if let kind = payload.kind, kind.utf8.count > CompanionFieldLimits.messageKind {
                return .error(400, "kind_too_long")
            }
            if payload.content.utf8.count > CompanionFieldLimits.messageContent {
                return .error(400, "content_too_long")
            }
            if let title = payload.title, title.utf8.count > CompanionFieldLimits.messageTitle {
                return .error(400, "title_too_long")
            }
            let messageId = payload.id ?? "msg_\(UUID().uuidString.lowercased())"
            let now = Date().timeIntervalSince1970
            do {
                try await database.upsertThread(
                    ThreadRecord(id: threadId, title: payload.title ?? threadId, updatedAt: now)
                )
                let record = MessageRecord(
                    id: messageId,
                    threadId: threadId,
                    role: payload.role ?? "user",
                    kind: payload.kind ?? "text",
                    content: payload.content,
                    createdAt: now
                )
                try await database.insertMessage(record)
                let normalizedSSERole = record.role == "assistant" ? "bot" : record.role
                broadcastEncodableSSE {
                    SSEMessageFramePayload(
                        kind: "message",
                        seq: $0,
                        threadId: threadId,
                        message: SSEMessageItemPayload(
                            id: messageId,
                            role: normalizedSSERole,
                            kind: record.kind,
                            at: now * 1000.0,
                            text: record.content
                        )
                    )
                }
                return .json(201, [
                    "id": messageId,
                    "threadId": threadId,
                    "role": record.role,
                    "content": record.content,
                ])
            } catch {
                return .error(500, "failed_to_save_message")
            }

        case .interruptThread(let threadId):
            guard nativeChat == nil else { return .error(403, "Use the bot or room Stop action for this conversation.") }
            struct InterruptPayload: Encodable {
                let ok: Bool
                let threadId: String
            }
            interruptedThreadIds.insert(threadId)
            broadcastEncodableSSE {
                SSEThreadInterruptedPayload(kind: "thread.interrupted", seq: $0, threadId: threadId)
            }
            return .json(200, InterruptPayload(ok: true, threadId: threadId))
        }
    }

    // MARK: - Network.framework Listener

    #if canImport(Network)
    /// How the cleartext device port is bound.  The port carries the pairing
    /// credential, the minted bearer token and every transcript frame in the
    /// clear, so it binds loopback by default and a routable address only
    /// through an explicit LAN opt-in, mirroring `companion/src/lan-policy.ts`
    /// (`DEFAULT_LAN_POLICY`, `CLEARTEXT_LAN_ENV`).
    public struct ListenerOptions: Sendable, Equatable {
        /// The address the listener binds when the LAN opt-in is off.
        public var bindAddress: String
        /// Set only by an explicit LAN opt-in; it is the only way off loopback.
        public var allowCleartextLAN: Bool
        /// The Bonjour instance name to advertise under `_botfleet._tcp`, or
        /// nil to advertise nothing.  Added for the Mac app's listener
        /// lifecycle (BF-2590); the default keeps every existing caller as it
        /// was.  Ignored unless `allowCleartextLAN` is set, because an
        /// advertisement of a loopback-bound listener, which the phone cannot
        /// connect to, only confuses it.
        public var advertisedName: String?

        public init(bindAddress: String = "127.0.0.1", allowCleartextLAN: Bool = false, advertisedName: String? = nil) {
            self.bindAddress = bindAddress
            self.allowCleartextLAN = allowCleartextLAN
            self.advertisedName = advertisedName
        }

        /// The address actually bound.
        public var resolvedBindAddress: String {
            allowCleartextLAN ? "0.0.0.0" : bindAddress
        }
    }

    /// Starts the listener and answers the port it bound once the socket is
    /// ready, or throws the listener's own fatal error; a waiting start
    /// remains pending and can be stopped while networking recovers.
    /// The port is read back from the listener, never from the number asked for,
    /// so a system-chosen port is reported truly.  A second start replaces the
    /// first listener instead of leaking it beside the new one.
    @discardableResult
    public func startListening(
        port: UInt16 = 0,
        options: ListenerOptions = ListenerOptions(),
        onUpdate: @escaping @Sendable (CompanionListenerUpdate) async -> Void = { _ in }
    ) async throws -> UInt16? {
        // Reserve this request without stopping a healthy listener during
        // validation, runtime activation or replacement construction.
        listenerGeneration &+= 1
        let generation = listenerGeneration
        let nwPort: NWEndpoint.Port
        if port == 0 {
            nwPort = .any
        } else {
            guard let resolved = NWEndpoint.Port(rawValue: port) else {
                throw NativeCompanionServerError.invalidPort(port)
            }
            nwPort = resolved
        }
        try await nativeRuntime?.activate(pollIntervalSeconds: 1)
        guard generation == listenerGeneration else { throw CancellationError() }
        if nativeChat == nil, let pairedChatHost {
            _ = await pairedChatHost.attachPairedChat(to: self)
        }
        guard generation == listenerGeneration else { throw CancellationError() }
        let listener = try NWListener(using: .tcp, on: nwPort)
        // Loopback by default: the cleartext device port must not be reachable
        // from the network unless someone opted in on purpose.
        listener.parameters.requiredLocalEndpoint = .hostPort(
            host: NWEndpoint.Host(options.resolvedBindAddress),
            port: nwPort
        )
        if let advertisedName = options.advertisedName, options.allowCleartextLAN {
            // The phone's browser (`ios/App/Discovery.swift`) looks for this
            // type and shows the instance name; the registration is withdrawn
            // when the listener is cancelled.  A loopback-bound listener is
            // never advertised, whatever the caller asked: the phone could not
            // connect to it.
            listener.service = NWListener.Service(name: advertisedName, type: CompanionListenerAdvertisement.serviceType)
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            Task {
                await self.acceptConnection(connection, listenerGeneration: generation)
            }
        }
        // A replacement on the same port needs a bind handoff: it cannot
        // become ready while the old listener still owns that address.
        let previous = self.listener
        if previous != nil { retireListenerProfileAccess() }
        self.listener = listener
        activeListenerGeneration = generation
        listenerUpdateSequence = 0
        previous?.cancel()
        // The listener reports each state on its queue.  The first report that
        // settles the start resumes the continuation; waiting retains the
        // socket and a later ready event restores its visible state.
        let settlement = ListenerStartSettlement()
        do {
            let bound: UInt16? = try await withCheckedThrowingContinuation { continuation in
                // Weak, so the handler never keeps its own listener alive.
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    switch state {
                    case .ready:
                        let port = listener?.port?.rawValue
                        let update = CompanionListenerUpdate(sequence: settlement.nextSequence(), event: .ready(port: port))
                        Task {
                            if let listener { await self?.listenerChanged(listener, update: update, onUpdate: onUpdate) }
                            settlement.once { continuation.resume(returning: port) }
                        }
                    case .waiting(let error):
                        let update = CompanionListenerUpdate(sequence: settlement.nextSequence(), event: .waiting(reason: error.localizedDescription))
                        Task {
                            if let listener { await self?.listenerChanged(listener, update: update, onUpdate: onUpdate) }
                        }
                    case .failed(let error):
                        let update = CompanionListenerUpdate(sequence: settlement.nextSequence(), event: .failed(reason: error.localizedDescription))
                        // Reserve the fatal outcome before cancellation or a
                        // delayed ready task can settle the pending start.
                        settlement.reserveFailure(error)
                        Task {
                            if let listener { await self?.listenerChanged(listener, update: update, onUpdate: onUpdate) }
                            settlement.finishFailure { continuation.resume(throwing: error) }
                        }
                    case .cancelled:
                        settlement.once { continuation.resume(throwing: CancellationError()) }
                    case .setup:
                        break
                    @unknown default:
                        break
                    }
                }
                listener.start(queue: listenerQueue)
            }
            await restoreWindowApprovalAccess(generation: generation)
            guard generation == listenerGeneration, self.listener === listener else {
                if let failure = settlement.failure { throw failure }
                throw CancellationError()
            }
            return bound
        } catch {
            // Only this start's listener is torn down: a stop that ran while
            // the start waited has already cleared or replaced it.
            if self.listener === listener {
                retireListenerProfileAccess()
                listener.cancel()
                self.listener = nil
                activeListenerGeneration = nil
            }
            throw error
        }
    }

    public func stopListening() async {
        stopListenerSocket()
        approvalDeliveryGeneration &+= 1
        for gate in approvalAuthorizations.values { gate.invalidate() }
        approvalAuthorizations.removeAll()
        await nativeChat?.closeInteractions()
        await nativeRuntime?.deactivatePolling()
    }

    private func stopListenerSocket() {
        listenerGeneration &+= 1
        retireListenerProfileAccess()
        listener?.cancel()
        listener = nil
    }

    private func retireListenerProfileAccess() {
        // Retiring a socket also retires its outstanding file claims. A
        // replacement must not revoke the device's existing approval turns.
        fileListenerAuthorization.invalidate()
        fileListenerAuthorization = NativeApprovalAuthorization()
        activeListenerGeneration = nil
        windowApprovalAccess.setLinkedDevices([])
        linkingApprovals.removeAll()
        for authorization in profileAuthorizations.values { authorization.invalidate() }
        profileAuthorizations.removeAll()
    }

    private func listenerChanged(
        _ changedListener: NWListener,
        update: CompanionListenerUpdate,
        onUpdate: @Sendable (CompanionListenerUpdate) async -> Void
    ) async {
        // A queued state from a replaced or intentionally stopped listener
        // cannot clear the current socket or overwrite a newer observation.
        guard listener === changedListener, update.sequence > listenerUpdateSequence else { return }
        listenerUpdateSequence = update.sequence
        if case .failed = update.event {
            retireListenerProfileAccess()
            changedListener.cancel()
            listener = nil
            activeListenerGeneration = nil
        }
        await onUpdate(update)
    }

    /// The bound port while the current listener is ready; nil during setup,
    /// waiting, after `stopListening`, or after a fatal listener failure.
    /// Read back from the listener rather than the number that was asked for.
    public var listeningPort: UInt16? {
        guard let listener, case .ready = listener.state else { return nil }
        return listener.port?.rawValue
    }

    private func acceptConnection(_ connection: NWConnection, listenerGeneration generation: UInt64) {
        guard activeListenerGeneration == generation else {
            connection.cancel()
            return
        }
        connection.start(queue: listenerQueue)
        receiveRequest(on: connection, buffer: Data(), listenerGeneration: generation)
    }

    /// Reads one HTTP request off the socket.  A body may arrive in more than
    /// one TCP segment, so the read continues until the declared
    /// `Content-Length` has arrived instead of taking the first segment as the
    /// whole request.  The completion runs on the listener queue, so every
    /// step back onto the actor hops through `Task`.
    private func receiveRequest(on connection: NWConnection, buffer: Data, listenerGeneration generation: UInt64) {
        guard generation == activeListenerGeneration else { connection.cancel(); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            var accumulated = buffer
            if let data, !data.isEmpty {
                accumulated.append(data)
            }
            if error != nil {
                connection.cancel()
                return
            }
            // The buffer holds the request before it is routed or
            // authenticated, so it is bounded.  A peer that keeps sending
            // must not be able to grow the process's memory.
            if accumulated.count > Self.maxRequestBytes {
                Self.rejectOversizedRequest(on: connection)
                return
            }
            // A declared length over the limit is refused before the body is
            // read, so the peer never gets to fill the buffer.
            if let declared = Self.declaredContentLength(accumulated), declared > Self.maxRequestBytes {
                Self.rejectOversizedRequest(on: connection)
                return
            }
            if Self.requestBodyIsComplete(accumulated) {
                Task {
                    await self?.handleIncomingRequest(accumulated, on: connection, listenerGeneration: generation)
                }
                return
            }
            if isComplete {
                connection.cancel()
                return
            }
            Task {
                await self?.receiveRequest(on: connection, buffer: accumulated, listenerGeneration: generation)
            }
        }
    }

    /// Answers a request whose declared or actual size is over the limit and
    /// closes the connection.
    private static func rejectOversizedRequest(on connection: NWConnection) {
        let response = CompanionHTTPResponse.error(413, "request_too_large")
        connection.send(content: serializeHTTPResponse(response), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    /// Serves one complete request off an accepted socket.
    private func handleIncomingRequest(_ raw: Data, on connection: NWConnection, listenerGeneration generation: UInt64) async {
        guard generation == activeListenerGeneration else { connection.cancel(); return }
        let remoteAddr = Self.extractRemoteAddress(from: connection.endpoint)
        guard let httpReq = Self.parseRawHTTPRequest(raw, remoteAddress: remoteAddr) else {
            connection.cancel()
            return
        }
        if httpReq.method == "GET" && httpReq.path == "/api/events" {
            streamEvents(over: connection, request: httpReq, listenerGeneration: generation)
            return
        }
        var response = await handleRequest(httpReq, acceptedByListener: generation)
        guard generation == activeListenerGeneration else { connection.cancel(); return }
        if response.statusCode == 200, Self.messageAttachmentRoute(httpReq) != nil {
            // Recheck the device at the socket handoff after the async read.
            if !isAuthenticated(httpReq) {
                response = .error(401, "pair this device from Phone settings in BotFleet on your computer")
            }
        }
        Self.deliverHTTPResponse(response) { wireData in
            connection.send(content: wireData, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// Carry the exact grant through response preparation and schedule only
    /// while that grant remains authorized. The transport completion runs outside the gate.
    static func deliverHTTPResponse(_ response: CompanionHTTPResponse, _ send: (Data) -> Void) {
        let bytes = serializeHTTPResponse(response)
        guard let authorization = response.windowAuthorization else { send(bytes); return }
        if authorization.whileAuthorized({ send(bytes) }) { return }
        send(serializeHTTPResponse(.error(409, "Approval access changed.\u{00A0} Refresh and try again.")))
    }

    /// Streams authorized frames onto an accepted socket and
    /// keeps the connection open, so `hello`, replays, `message`, `notify`, and
    /// `thread.interrupted` frames reach network clients.
    private func streamEvents(over connection: NWConnection, request: CompanionHTTPRequest, listenerGeneration: UInt64) {
        let deviceId: String
        let sinceSeq: Int?
        switch authorizeEventsStream(request) {
        case .authorized(let authorizedDeviceId, let parsedSinceSeq):
            deviceId = authorizedDeviceId
            sinceSeq = parsedSinceSeq
        case .rejected(let response):
            connection.send(content: Self.serializeHTTPResponse(response), completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let head = "HTTP/1.1 200 OK\r\n" +
            "Content-Type: text/event-stream\r\n" +
            "Cache-Control: private, no-cache, no-store\r\n" +
            "CDN-Cache-Control: no-store\r\n" +
            "Cloudflare-CDN-Cache-Control: no-store\r\n" +
            "Pragma: no-cache\r\n" +
            "Vary: Authorization\r\n" +
            "Connection: keep-alive\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        let subscription = subscribeSSEFrames(deviceId: deviceId, sinceSeq: sinceSeq)
        Task.detached { [weak self] in
            for await frame in subscription.stream {
                guard let self, await self.sendSSEFrame(
                    frame, on: connection, subscriberID: subscription.id, deviceID: deviceId,
                    listenerGeneration: listenerGeneration
                ) else { break }
            }
            await self?.removeSSESubscriber(id: subscription.id)
            connection.cancel()
        }
    }

    private func sendSSEFrame(
        _ frame: SSEFrame, on connection: NWConnection, subscriberID: UUID, deviceID: String, listenerGeneration: UInt64
    ) async -> Bool {
        if frame.window?.audience.permits(deviceID: deviceID) == true {
            _ = await currentWindowAuthorization(for: deviceID)
        }
        guard activeListenerGeneration == listenerGeneration, sseContinuationById[subscriberID] != nil else { return false }
        return await withCheckedContinuation { continuation in
            frame.deliver(to: deviceID) { body in
                connection.send(content: Data(body.utf8), completion: .contentProcessed { error in
                    continuation.resume(returning: error == nil)
                })
            }
        }
    }

    /// True when the accumulated bytes hold a whole HTTP request: the header
    /// block is terminated and the declared `Content-Length` body has arrived.
    static func requestBodyIsComplete(_ data: Data) -> Bool {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else {
            return false
        }
        let bodyLength = data.distance(from: separator.upperBound, to: data.endIndex)
        let declared = declaredContentLength(data) ?? 0
        guard declared > 0 else { return true }
        return bodyLength >= declared
    }

    /// The `Content-Length` declared in a request's header block, if the
    /// header block has arrived and the value is a number.
    static func declaredContentLength(_ data: Data) -> Int? {
        guard let separator = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let headData = data[data.startIndex..<separator.lowerBound]
        guard let head = String(data: headData, encoding: .utf8) else { return nil }
        for line in head.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "content-length" else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return Int(value)
        }
        return nil
    }

    private static func extractRemoteAddress(from endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            switch host {
            case .ipv4(let addr):
                return "\(addr)"
            case .ipv6(let addr):
                return "\(addr)"
            case .name(let name, _):
                return name
            @unknown default:
                // Fail closed: an endpoint kind this build does not understand
                // must not be treated as loopback by the BF-2489 gate.
                return NativeCompanionServer.unclassifiedRemoteAddress
            }
        default:
            return NativeCompanionServer.unclassifiedRemoteAddress
        }
    }

    public static func parseRawHTTPRequest(_ data: Data, remoteAddress: String = "127.0.0.1") -> CompanionHTTPRequest? {
        // Split at the first header terminator only: a body may itself contain
        // the separator, and everything after the first one is the body.
        let separator = Data("\r\n\r\n".utf8)
        let headData: Data
        let bodyData: Data
        if let range = data.range(of: separator) {
            headData = Data(data[data.startIndex..<range.lowerBound])
            bodyData = Data(data[range.upperBound...])
        } else {
            headData = data
            bodyData = Data()
        }
        guard let head = String(data: headData, encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let tokens = requestLine.split(separator: " ")
        guard tokens.count >= 2 else { return nil }
        let method = String(tokens[0])
        let path = String(tokens[1])

        let isFileSend = path.split(separator: "?", maxSplits: 1).first?.hasSuffix("/send-text-file") == true
        var sawLength = false
        var fieldNames = Set<String>()
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
                let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                if isFileSend {
                    guard !key.isEmpty, fieldNames.insert(key.lowercased()).inserted,
                          key.lowercased() != "transfer-encoding" else { return nil }
                    if key.lowercased() == "content-length" {
                        guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
                              Int(value) == bodyData.count else { return nil }
                        sawLength = true
                    }
                }
                headers[key] = value
            } else if isFileSend { return nil }
        }
        guard !isFileSend || (sawLength && data.count <= Self.maxRequestBytes) else { return nil }
        return CompanionHTTPRequest(
            method: method,
            path: path,
            headers: headers,
            body: bodyData.isEmpty ? nil : bodyData,
            remoteAddress: remoteAddress
        )
    }

    private static func reasonPhrase(for statusCode: Int) -> String {
        switch statusCode {
        case 200: return "OK"
        case 201: return "Created"
        case 202: return "Accepted"
        case 204: return "No Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 418: return "I'm a Teapot"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        case 503: return "Service Unavailable"
        default: return "Unknown"
        }
    }

    public static func serializeHTTPResponse(_ response: CompanionHTTPResponse) -> Data {
        var head = "HTTP/1.1 \(response.statusCode) \(reasonPhrase(for: response.statusCode))\r\n"
        // This serializer writes one response per socket. Live SSE writes its own headers.
        var headers = response.headers.filter { $0.key.lowercased() != "connection" }
        headers["Connection"] = "close"
        for (key, value) in privateResponseHeaders
        where !headers.keys.contains(where: { $0.lowercased() == key.lowercased() }) {
            headers[key] = value
        }
        headers["Content-Length"] = "\(response.body.count)"
        for (k, v) in headers.sorted(by: { $0.key < $1.key }) {
            head += "\(k): \(v)\r\n"
        }
        head += "\r\n"
        var out = Data(head.utf8)
        out.append(response.body)
        return out
    }
    #endif
}

#if canImport(Network)
/// Lets a Network.framework state handler, which fires once per state on the
/// listener's queue, resume a start's continuation exactly once.
final class ListenerStartSettlement: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false
    private var sequence: UInt64 = 0
    private var reservedFailure: NWError?

    var failure: NWError? {
        lock.lock()
        defer { lock.unlock() }
        return reservedFailure
    }

    func reserveFailure(_ error: NWError) {
        lock.lock()
        if reservedFailure == nil { reservedFailure = error }
        lock.unlock()
    }

    func nextSequence() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        sequence &+= 1
        return sequence
    }

    func once(_ body: () -> Void) {
        finish(allowReservedFailure: false, body)
    }

    func finishFailure(_ body: () -> Void) {
        finish(allowReservedFailure: true, body)
    }

    private func finish(allowReservedFailure: Bool, _ body: () -> Void) {
        lock.lock()
        let first = !settled && (reservedFailure == nil || allowReservedFailure)
        if first { settled = true }
        lock.unlock()
        if first { body() }
    }
}
#endif
