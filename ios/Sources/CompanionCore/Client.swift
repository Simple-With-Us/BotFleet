// The companion API client.
//
// Everything the phone can do to the harness, in one place. The rules it
// encodes come from the default-deny policy in `companion/src/routes.ts`: a
// paired phone may chat, answer approvals, and read rooms — it may not touch
// credentials, pairing, or the Local VM. Those routes are simply absent here
// rather than present and failing at runtime.
import Foundation

public enum CompanionHostKind: String, Codable, Hashable, Sendable {
    case mac
    case server
}

/// Where a companion connects, and with what. The token is *not* held here
/// — it lives in the keychain and is handed to the client at construction,
/// so a `Connection` can be written to disk without writing a credential.
public struct Connection: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    /// What the computer calls itself, e.g. "Ada Lovelace's computer".
    public var name: String
    public var host: String
    public var port: Int
    /// Every other address the computer answered on at pairing time, best
    /// first — the tailnet name, the LAN address, the sidecar's mDNS name.
    /// Optional so connections saved before fallbacks existed still decode.
    /// Read through `orderedHosts`; policy-bound hosted connections may have
    /// no legacy HTTP host because their complete route lives in `endpoints`.
    public var hosts: [String]?
    /// Complete route currently being dialed. Absent on connections saved by
    /// older app builds, where `host` + `port` still mean direct HTTP.
    public var activeEndpoint: CompanionEndpoint?
    /// Full routes advertised by a newer desktop. Each carries its own scheme
    /// and port so hosted HTTPS can coexist with local HTTP fallbacks.
    public var endpoints: [CompanionEndpoint]?
    /// The route kinds this pairing explicitly authorized. `nil` is reserved
    /// for connections saved by older app versions and retains their legacy
    /// failover behavior. New pairings always persist a non-nil policy, with
    /// hosted HTTPS included as the one universally safe future upgrade.
    public var allowedRouteKinds: Set<CompanionEndpointKind>?
    /// Exact cleartext origins the pairing consent screen authorized. New
    /// policies persist an empty set for hosted/Tailscale and one selected
    /// LAN or Bonjour origin for local pairing. Absent alongside a nil kind
    /// policy on connections saved before route consent existed.
    public var allowedLocalRouteURLs: Set<String>?
    /// The last placement the paired Mac advertised. Nil until it says, on an
    /// older Mac, and for a phone paired only with the server. It says which
    /// side owns the work, and so whether the server's bridge leads the
    /// route walk (`prefersBridge`).
    public var placement: NativePlacementMode?
    /// The phone's pairing with the server's companion bridge, held beside
    /// this one. The bridge keeps its own device registry and shares no
    /// secret with the Mac, so it is a pairing of its own: its own routes,
    /// and its own token in the keychain under its own id. Nil until a
    /// bridge invite is scanned. Read and write it through
    /// `bridgeConnection`.
    public var bridge: CompanionBridgePairing?
    /// Owner override on iPhone to prefer the direct server connection even
    /// when the paired Mac is asleep or not advertising `serverFirst`.
    public var preferDirectServer: Bool?
    /// What answered the pairing request. Older saved pairings omit it and
    /// can learn it from the same authorized host after a successful sync.
    public var pairedHostKind: CompanionHostKind?

    public init(
        id: String = UUID().uuidString,
        name: String,
        host: String,
        port: Int,
        hosts: [String]? = nil,
        activeEndpoint: CompanionEndpoint? = nil,
        endpoints: [CompanionEndpoint]? = nil,
        allowedRouteKinds: Set<CompanionEndpointKind>? = nil,
        allowedLocalRouteURLs: Set<String>? = nil,
        placement: NativePlacementMode? = nil,
        bridge: Connection? = nil,
        preferDirectServer: Bool? = nil,
        pairedHostKind: CompanionHostKind? = nil
    ) {
        self.id = id
        self.name = name
        self.host = Self.urlHost(host)
        self.port = port
        self.hosts = hosts
        self.activeEndpoint = activeEndpoint
        self.endpoints = endpoints
        self.allowedRouteKinds = allowedRouteKinds
        self.allowedLocalRouteURLs = allowedLocalRouteURLs
        self.placement = placement
        self.bridge = CompanionBridgePairing.holding(bridge)
        self.preferDirectServer = preferDirectServer
        self.pairedHostKind = pairedHostKind
    }

    /// The representation `URLComponents.host` accepts for a literal IPv6
    /// address. It adds brackets exactly once and leaves DNS/IPv4 names alone.
    /// A scope zone on a link-local IPv6 address is intentionally retained;
    /// URLComponents percent-encodes it when it builds the URL.
    ///
    /// An interface zone on anything *else* is dropped. `NWEndpoint.Host`
    /// describes a resolved IPv4 address with the interface it arrived on
    /// ("192.168.1.3%en0"); the zone carries no meaning there and
    /// URLComponents refuses it as a host, which made a Bonjour-discovered
    /// computer fail with "that address doesn't look right".
    public static func urlHost(_ host: String) -> String {
        var bare: String
        if host.hasPrefix("["), host.hasSuffix("]") {
            bare = String(host.dropFirst().dropLast())
        } else {
            bare = host
        }
        if bare.contains(":") { return "[\(bare)]" }
        if let zone = bare.firstIndex(of: "%") { bare = String(bare[..<zone]) }
        return bare
    }

    /// Parse a manually entered companion address. A bare IPv6 literal uses
    /// the default port; an explicit IPv6 port must use `[address]:port`, the
    /// same unambiguous form browsers and command-line tools use.
    public static func parse(_ text: String, defaultPort: Int = 8810) -> Connection? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercased = trimmed.lowercased()
        if lowercased.hasPrefix("http://") || lowercased.hasPrefix("https://") {
            let kind: CompanionEndpointKind
            if lowercased.hasPrefix("https://") {
                kind = .hosted
            } else {
                let parsedHost = URLComponents(string: trimmed)?.host ?? ""
                kind = CompanionEndpoint.inferredDirectKind(parsedHost)
            }
            guard let endpoint = CompanionEndpoint(
                url: trimmed,
                kind: kind,
                priority: 0
            ) else { return nil }
            return Connection(
                name: endpoint.host,
                host: endpoint.host,
                port: endpoint.port,
                activeEndpoint: endpoint,
                endpoints: [endpoint]
            )
        }
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard !trimmed.isEmpty else { return nil }

        var host = trimmed
        var port = defaultPort
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let parsed = Int(rest.dropFirst()) else { return nil }
                port = parsed
            }
        } else {
            let colonCount = trimmed.reduce(into: 0) { count, character in
                if character == ":" { count += 1 }
            }
            if colonCount == 1, let colon = trimmed.lastIndex(of: ":") {
                host = String(trimmed[..<colon])
                guard let parsed = Int(trimmed[trimmed.index(after: colon)...]) else { return nil }
                port = parsed
            }
        }

        guard !host.isEmpty,
              !host.contains(where: { $0.isWhitespace || "/?#[]".contains($0) }),
              (1...65535).contains(port)
        else { return nil }
        return Connection(name: host, host: host, port: port)
    }

    /// Hosted routes use ordinary certificate-validated HTTPS. A connection
    /// saved by an older app still falls back to direct HTTP below.
    ///
    /// The bearer token goes out in a header on every request, so anyone who
    /// can observe the path between phone and computer can lift it and use it
    /// until the device is revoked. What that means in practice depends
    /// entirely on how you reach the computer, and the supported routes are
    /// not equivalent:
    ///
    /// - **Over hosted HTTPS** — the default remote route — ordinary TLS
    ///   encrypts the connection and authenticates the public endpoint.
    /// - **Over a tailnet**, the traffic is inside WireGuard before it reaches
    ///   any network, so it is encrypted and authenticated end to end even
    ///   though this URL says `http`.
    /// - **Over a LAN**, it is cleartext on that network. Trust it exactly as
    ///   far as you trust everyone on the wifi: fine at home, not fine on a
    ///   café or conference network — pair over the tailnet there instead.
    ///
    /// TLS is not a drop-in improvement here, which is why it is not simply
    /// switched on. A self-signed certificate on a LAN address is a
    /// certificate nothing can validate, so it would have to be pinned at
    /// pairing time and re-pinned whenever the sidecar regenerates it — a
    /// meaningful amount of machinery. Hosted HTTPS and the tailnet carry
    /// encryption; the LAN path is documented as trusted-network-only, and
    /// pinned TLS is what it needs before it could claim otherwise. See
    /// `docs/ios-companion.md`.
    public var baseURL: URL? {
        if let activeEndpoint {
            guard allowsEndpoint(activeEndpoint) else { return nil }
            return activeEndpoint.baseURL
        }
        guard let direct = CompanionEndpoint.direct(
            host: host,
            port: port,
            priority: 0
        ), allowsEndpoint(direct) else { return nil }
        return direct.baseURL
    }
}

/// A pairing held inside another one: the phone's pairing with the server's
/// companion bridge, kept beside its pairing with the Mac. A struct cannot
/// hold itself, not even optionally; an enum boxes its payload, so it can
/// hold the struct. On disk it is the plain connection, with no wrapper.
public indirect enum CompanionBridgePairing: Codable, Hashable, Sendable {
    case paired(Connection)

    /// `nil` for `nil`, and a pairing that holds no pairing of its own: the
    /// server is the end of the line.
    static func holding(_ connection: Connection?) -> CompanionBridgePairing? {
        guard var connection else { return nil }
        connection.bridge = nil
        connection.pairedHostKind = .server
        return .paired(connection)
    }

    /// The bridge pairing as the connection it is.
    public var connection: Connection {
        get {
            switch self {
            case let .paired(connection): return connection
            }
        }
        set { self = .paired(newValue) }
    }

    public init(from decoder: Decoder) throws {
        self = .paired(try Connection(from: decoder))
        // Whatever was written under the server holds no server of its own.
        connection.bridge = nil
        connection.pairedHostKind = .server
    }

    public func encode(to encoder: Encoder) throws {
        try connection.encode(to: encoder)
    }
}

/// A pairing window handed from the desktop to the app as a QR/deep link.
/// It contains only the address and a short-lived, single-use credential.
/// New desktop builds put a high-entropy token in the QR; older builds carry
/// the same six-digit code shown on screen. The long-lived device token is
/// created later by `CompanionClient.pair` and never appears in the link.
public struct PairingInvite: Equatable, Sendable {
    public let connection: Connection
    public let credential: String
    /// Who the invite pairs the phone with. `.bridge` is the server's
    /// companion bridge: a phone already paired with a Mac keeps that
    /// pairing and adds the server beside it (`Connection.bridgeConnection`).
    /// Any other invite is a computer, and replaces the pairing as before.
    public let role: Role

    public enum Role: Equatable, Sendable {
        case computer
        case bridge
    }

    public init(connection: Connection, credential: String, role: Role = .computer) {
        self.connection = connection
        self.credential = credential
        self.role = role
    }

    public static func parse(_ url: URL) -> PairingInvite? {
        guard CompanionURLScheme.accepts(url.scheme),
              url.host?.lowercased() == "pair",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }

        var values: [String: String] = [:]
        for item in components.queryItems ?? [] {
            guard values[item.name] == nil, let value = item.value else { return nil }
            values[item.name] = value
        }
        guard let address = values["address"],
              let credential = Self.credential(from: values),
              var connection = Connection.parse(address)
        else { return nil }

        if let name = values["name"]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            let cleaned = name.filter {
                (!$0.isASCII && !$0.isNewline) || $0.asciiValue.map { $0 >= 32 && $0 != 127 } == true
            }
            if !cleaned.isEmpty { connection.name = String(cleaned.prefix(80)) }
        }
        // The desktop's ordered fallback list, comma-joined. Advisory rather
        // than load-bearing: a bad entry costs one failed dial when its turn
        // comes, so unusable candidates are dropped instead of failing the
        // whole invite. 253 bytes is the DNS name ceiling.
        if let list = values["hosts"] {
            let candidates = list.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { candidate in
                    !candidate.isEmpty && candidate.utf8.count <= 253 &&
                        !candidate.contains(where: { $0.isWhitespace || "/?#".contains($0) })
                }
            if !candidates.isEmpty { connection.hosts = Array(candidates.prefix(8)) }
        }
        if let encoded = values["endpoints"] {
            guard let endpoints = Self.decodeEndpoints(encoded) else { return nil }
            connection.endpoints = endpoints
            connection = connection.dialing(endpoints[0])
        }
        // Absent is a computer. Anything present but the one word the Mac
        // app writes for the server rejects the invite, as a bad route list
        // does, rather than guessing who it pairs with.
        if let role = values["role"], role != "bridge" { return nil }
        connection.establishRoutePolicyFromInvite()
        return PairingInvite(
            connection: connection,
            credential: credential,
            role: values["role"] == nil ? .computer : .bridge
        )
    }

    /// Unpadded base64url JSON keeps the typed array in one unambiguous query
    /// value. A present-but-invalid value rejects the invite instead of
    /// quietly downgrading a hosted HTTPS QR to its legacy HTTP address.
    private static func decodeEndpoints(_ encoded: String) -> [CompanionEndpoint]? {
        guard !encoded.isEmpty,
              encoded.utf8.count <= 8_192,
              encoded.utf8.allSatisfy({
                  (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || $0 == 45 || $0 == 95
              })
        else { return nil }

        var base64 = encoded.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let decoded = try? JSONDecoder().decode([CompanionEndpoint].self, from: data),
              !decoded.isEmpty,
              decoded.count <= 8
        else { return nil }

        let stable = decoded.enumerated().sorted {
            $0.element.priority == $1.element.priority
                ? $0.offset < $1.offset
                : $0.element.priority < $1.element.priority
        }.map(\.element)
        var seen = Set<String>()
        let unique = stable.filter { seen.insert($0.url).inserted }
        return unique.isEmpty ? nil : unique
    }

    private static func credential(from values: [String: String]) -> String? {
        if let token = values["token"] {
            guard token.hasPrefix("omb_pair_"),
                  token.utf8.count == 52,
                  token.dropFirst("omb_pair_".count).utf8.allSatisfy({
                      (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95
                  })
            else { return nil }
            return token
        }
        guard let code = values["code"],
              code.utf8.count == 6,
              code.utf8.allSatisfy({ (48...57).contains($0) })
        else { return nil }
        return code
    }
}

/// The server response together with the endpoint that actually answered.
/// Pairing has to persist the winner, not merely the first address printed in
/// a QR code, or the next launch repeats the same dead route.
public struct PairingOutcome: Sendable {
    public let response: PairResponse
    public let connection: Connection

    public init(response: PairResponse, connection: Connection) {
        self.response = response
        var paired = connection
        paired.pairedHostKind = response.isBridge ? .server : .mac
        self.connection = paired
    }
}

/// None of the addresses advertised for a computer answered the companion
/// health check. Kept distinct from a pairing rejection: this invite is still
/// valid and the UI can offer Retry without making someone scan it again.
public struct PairingRouteError: Error, LocalizedError, Equatable, Sendable {
    public let attemptedHosts: [String]

    public init(attemptedHosts: [String]) {
        self.attemptedHosts = attemptedHosts
    }

    public var errorDescription: String? {
        let routes = attemptedHosts.joined(separator: ", ")
        return "Couldn’t reach this computer through any available route (\(routes)). Keep Phone access turned on in BotFleet, then try again."
    }
}

public enum APIError: Error, LocalizedError, Sendable {
    /// The harness answered, and said no.
    case status(code: Int, message: String?)
    /// Could not reach it at all.
    case transport(String)
    case badURL

    public var errorDescription: String? {
        switch self {
        case let .status(code, message):
            if let message { return message }
            switch code {
            case 401: return "This phone is not paired with that computer."
            case 403: return "That can only be done on the computer itself."
            case 404: return "That is no longer there."
            case 409: return "The bot is busy — stop it first."
            default: return "The computer answered with an error (\(code))."
            }
        case let .transport(detail):
            return detail
        case .badURL:
            return "That address doesn't look right."
        }
    }

    /// The one error that means "stop retrying and send them back to
    /// pairing" rather than "try again in a moment".
    public var isUnauthorized: Bool {
        if case let .status(code, _) = self { return code == 401 }
        return false
    }

    /// The request could have reached the host before the response failed.
    public var isAmbiguousSendFailure: Bool {
        switch self {
        case .transport, .status(code: 502, message: _), .status(code: 504, message: _): return true
        default: return false
        }
    }

    public var isNotFound: Bool {
        if case let .status(code, _) = self { return code == 404 }
        return false
    }

    public var isConflict: Bool {
        if case let .status(code, _) = self { return code == 409 }
        return false
    }

    /// The HTTP status the harness answered with, when it answered at all.
    public var statusCode: Int? {
        if case let .status(code, _) = self { return code }
        return nil
    }

    public var isCancellation: Bool {
        if case let .transport(detail) = self {
            let lower = detail.lowercased()
            return lower == "cancelled" || lower == "canceled"
        }
        return false
    }
}

public struct CompanionClient: Sendable {
    public let connection: Connection
    private let token: String?
    private let session: URLSession
    private let gateCredential: HostGateCredential?
    private let hostOrigin: HostOrigin?
    private let requiresDirectResponse: Bool

    public init(connection: Connection, token: String?, session: URLSession = .shared, gateCredential: HostGateCredential? = nil, hostOrigin: HostOrigin? = nil) {
        self.init(connection: connection, token: token, session: session, gateCredential: gateCredential,
                  hostOrigin: hostOrigin, requiresDirectResponse: false)
    }

    private init(
        connection: Connection, token: String?, session: URLSession, gateCredential: HostGateCredential?,
        hostOrigin: HostOrigin?, requiresDirectResponse: Bool
    ) {
        self.connection = connection
        self.token = token
        self.session = session
        self.gateCredential = gateCredential
        self.hostOrigin = hostOrigin ?? gateCredential?.origin
        self.requiresDirectResponse = requiresDirectResponse
    }

    // MARK: - Requests

    private func makeRequest(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: [String: Any]? = nil,
        percentEncodedPath: Bool = false, percentEncodedQuery: String? = nil
    ) throws -> URLRequest {
        guard let base = connection.baseURL,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { throw APIError.badURL }
        if percentEncodedPath {
            components.percentEncodedPath = path
        } else {
            components.path = path
        }
        if let percentEncodedQuery { components.percentEncodedQuery = percentEncodedQuery }
        else { components.queryItems = query.isEmpty ? nil : query }
        guard let url = components.url else { throw APIError.badURL }
        if let hostOrigin, !hostOrigin.contains(url) { throw SavedHostError.differentOrigin }

        var request = URLRequest(url: url)
        request.httpMethod = method
        // Short on purpose. These are calls to a computer on the same
        // network; if it does not answer in twenty seconds it is not going
        // to. The default sixty leaves someone watching a spinner long
        // enough to assume the app is broken rather than the address wrong.
        request.timeoutInterval = 20
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let gateCredential { try gateCredential.authorize(&request) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    /// Encodable request bodies are used for contracts where omitted and null
    /// have different meanings. JSONSerialization cannot preserve that type
    /// distinction without rebuilding the object by hand at every call site.
    private func makeRequest<Body: Encodable>(
        _ method: String,
        _ path: String,
        encodedBody body: Body,
        percentEncodedPath: Bool = false,
        query: [URLQueryItem] = []
    ) throws -> URLRequest {
        var request = try makeRequest(method, path, query: query, percentEncodedPath: percentEncodedPath)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        return request
    }

    @discardableResult
    private func send<T: Decodable>(
        _ request: URLRequest, as type: T.Type, followsRedirects: Bool = true
    ) async throws -> T {
        let (data, response) = try await perform(request, followsRedirects: followsRedirects)
        try Self.check(response, data)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    private func send(_ request: URLRequest) async throws {
        let (data, response) = try await perform(request)
        try Self.check(response, data)
    }

    /// Only requests carrying an idempotency key use this retry path.  The
    /// request is constructed once, so the retry cannot acquire a new key
    /// after the server committed the first attempt but its response was lost.
    private func sendIdempotent<T: Decodable>(
        _ request: URLRequest, as type: T.Type, retryOnTransportFailure: Bool
    ) async throws -> T {
        do {
            return try await send(request, as: type)
        } catch let error as APIError {
            guard retryOnTransportFailure, case .transport = error else { throw error }
            try Task.checkCancellation()
            return try await send(request, as: type)
        }
    }

    private func perform(_ request: URLRequest, followsRedirects: Bool = true) async throws -> (Data, URLResponse) {
        do {
            if let hostOrigin, request.url.map(hostOrigin.contains) != true { throw SavedHostError.differentOrigin }
            if requiresDirectResponse {
                var uncached = request
                uncached.cachePolicy = .reloadIgnoringLocalCacheData
                let result = try await session.data(for: uncached, delegate: NoRedirectPolicy())
                guard result.1.url == uncached.url else { throw SavedHostError.differentOrigin }
                return result
            }
            let delegate: URLSessionTaskDelegate?
            if followsRedirects {
                delegate = hostOrigin.map { HostOriginRedirectPolicy(origin: $0) }
            } else {
                delegate = DocumentFeedbackRedirectPolicy()
            }
            return try await session.data(for: request, delegate: delegate)
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled || error is CancellationError {
                throw CancellationError()
            }
            if let error = error as? SavedHostError { throw error }
            throw APIError.transport(error.localizedDescription)
        }
    }

    /// Turn a non-2xx into an `APIError` carrying the harness's own message.
    /// Those messages are written for people, so passing them through beats
    /// inventing a different client-side explanation here. Captured fixtures
    /// intentionally preserve the current server contract verbatim.
    static func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard !(200...299).contains(http.statusCode) else { return }
        let message = try? JSONDecoder().decode(APIErrorBody.self, from: data).error
        throw APIError.status(code: http.statusCode, message: message)
    }

    /// A route only the Mac window builds, such as team import or file
    /// export. It goes by the same address, token, gate
    /// credential and origin fence as every other call.  The path arrives as
    /// an argument rather than written here, so this file stays the list of
    /// routes the paired phone can reach;  the test that reads it also holds
    /// every caller of this method inside a file the phone does not compile.
    /// `timeout` is the idle interval in seconds;  an export that reads the
    /// whole store before its first byte takes a longer one.
    static func computerQuery(_ query: [URLQueryItem]) -> String? {
        guard !query.isEmpty else { return nil }
        var components = URLComponents()
        components.queryItems = query
        // URLComponents leaves '+' alone. The harness's URLSearchParams
        // treats it as a space, so encode the literal before sending it.
        return components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }

    func computerRoute(
        _ method: String,
        _ path: String,
        body: Data? = nil,
        query: [URLQueryItem] = [],
        timeout: TimeInterval = 20,
        expectedDirectStatus: Int? = nil
    ) async throws -> Data {
        var request = try makeRequest(method, path, percentEncodedQuery: Self.computerQuery(query))
        request.timeoutInterval = timeout
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        if expectedDirectStatus != nil {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            try Task.checkCancellation()
        }
        let (data, response) = try await perform(request, followsRedirects: expectedDirectStatus == nil)
        try Self.check(response, data)
        if let expectedDirectStatus {
            guard let http = response as? HTTPURLResponse,
                  http.statusCode == expectedDirectStatus, http.url == request.url else {
                throw APIError.transport("The computer couldn’t confirm the requested action.")
            }
        }
        return data
    }

    // MARK: - Pairing

    /// Redeem a one-time pairing credential for a device token. The only call
    /// made without a device token.
    public static func pair(
        connection: Connection,
        credential: String,
        deviceName: String,
        pairRequestId: String? = nil,
        session: URLSession = .shared
    ) async throws -> PairResponse {
        let client = CompanionClient(connection: connection, token: nil, session: session)
        // A six-digit credential is an older desktop or manual entry. Keep
        // its field name for compatibility; new QR credentials use the
        // explicit field and are never persisted by the app.
        let key = credential.utf8.count == 6 && credential.utf8.allSatisfy({ (48...57).contains($0) })
            ? "code"
            : "credential"
        var body: [String: Any] = [key: credential, "deviceName": deviceName]
        if let pairRequestId { body["pairRequestId"] = pairRequestId }
        var pairRequest = try client.makeRequest(
            "POST",
            "/api/pair",
            body: body
        )
        // Pairing is allowed to move to another advertised route. One dead
        // address must not consume the default twenty-second API deadline.
        pairRequest.timeoutInterval = 8
        return try await client.send(pairRequest, as: PairResponse.self)
    }

    /// Resolve the multi-address invite before consuming its credential.
    ///
    /// Health probes are non-mutating and run together, so a dead protected
    /// route cannot sit in front of another protected route for twenty
    /// seconds. Cleartext LAN/Bonjour routes are deliberately excluded unless
    /// that exact route is the user's preferred, explicit choice; neither a
    /// pairing credential nor the later bearer token is sprayed onto the
    /// current wifi merely because a private address was once advertised.
    /// Only the first response that identifies itself as BotFleet receives
    /// the one-time pairing POST. The request id makes that redemption safely
    /// replayable by newer desktop builds if its response is lost in transit.
    public static func pairFirstReachable(
        connection: Connection,
        credential: String,
        deviceName: String,
        pairRequestId: String = UUID().uuidString,
        session: URLSession = .shared
    ) async throws -> PairingOutcome {
        let automaticEndpoints = connection.automaticEndpoints
        let candidates = automaticEndpoints.map(connection.dialing)
        let attemptedRoutes = automaticEndpoints.map(\.url)
        var remaining = candidates
        while !remaining.isEmpty {
            guard let winner = await firstHealthy(in: remaining, session: session) else {
                throw PairingRouteError(attemptedHosts: attemptedRoutes)
            }
            remaining.remove(at: winner.offset)
            do {
                let response = try await pair(
                    connection: winner.connection,
                    credential: credential,
                    deviceName: deviceName,
                    pairRequestId: pairRequestId,
                    session: session
                )
                return PairingOutcome(response: response, connection: winner.connection)
            } catch let error as APIError {
                // Credential/client errors are authoritative and must not be
                // sprayed at another address. Transport failures and gateway
                // errors belong to this route, though — the Mac may even have
                // committed the device before the proxy failed. New desktops
                // replay this exact request id safely through a fallback.
                if case .transport = error { continue }
                if ConnectionAdvice.shouldTryAnotherRoute(after: error) { continue }
                throw error
            } catch {
                // URL loading and decoding failures are likewise ambiguous.
                // Keep the logical request id and try another verified route.
                continue
            }
        }
        throw PairingRouteError(attemptedHosts: attemptedRoutes)
    }

    /// Probe every candidate together, but respect the advertised security
    /// order. A quick cleartext LAN response must not outrank an encrypted
    /// tailnet route that answers a moment later. A lower-priority result is
    /// selected as soon as every route before it has conclusively failed.
    private static func firstHealthy(
        in candidates: [Connection],
        session: URLSession,
        timeout: TimeInterval = 4,
        requiresDirectResponse: Bool = false
    ) async -> (offset: Int, connection: Connection)? {
        await withTaskGroup(
            of: (Int, Bool).self,
            returning: (offset: Int, connection: Connection)?.self
        ) { group in
            for (offset, candidate) in candidates.enumerated() {
                group.addTask {
                    (offset, await healthy(candidate, session: session, timeout: timeout,
                                           requiresDirectResponse: requiresDirectResponse))
                }
            }
            var results = [Bool?](repeating: nil, count: candidates.count)
            for await (offset, isHealthy) in group {
                results[offset] = isHealthy
                for priority in candidates.indices {
                    guard let resolved = results[priority] else { break }
                    if resolved {
                        group.cancelAll()
                        return (priority, candidates[priority])
                    }
                }
            }
            return nil
        }
    }

    private struct HealthIdentity: Decodable {
        let app: String
        // Older sidecars did not include readiness; their 2xx identity was
        // already the complete health signal.
        let ready: Bool?
    }

    static func healthy(
        _ connection: Connection, session: URLSession, timeout: TimeInterval, requiresDirectResponse: Bool
    ) async -> Bool {
        do {
            let client = CompanionClient(connection: connection, token: nil, session: session, gateCredential: nil,
                                         hostOrigin: nil, requiresDirectResponse: requiresDirectResponse)
            var request = try client.makeRequest("GET", "/api/health")
            request.timeoutInterval = timeout
            let (data, response) = try await client.perform(request)
            guard !Task.isCancelled,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode)
            else { return false }
            let identity = try JSONDecoder().decode(HealthIdentity.self, from: data)
            let app = identity.app.lowercased()
            guard app == "botfleet", identity.ready != false else { return false }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Reading

    /// Refresh the routes this already-paired phone can use. The sidecar owns
    /// this small authenticated response; it is not forwarded to the harness
    /// and it contains no account or pairing credential.
    public func connectionMetadata() async throws -> CompanionConnectionMetadata {
        try await send(
            try makeRequest("GET", "/api/companion/endpoints"),
            as: CompanionConnectionMetadata.self
        )
    }

    /// Hydrate. `messages` opts into the paged shape — the newest n per
    /// thread, with screen captures reduced to a flag.
    public func fleet(messages: Int? = 50) async throws -> Fleet {
        let query = messages.map { [URLQueryItem(name: "messages", value: String($0))] } ?? []
        return try await send(try makeRequest("GET", "/api/bots", query: query), as: Fleet.self)
    }

    /// Ask the existing roster route for no transcript rows and decode only
    /// the advertised write features. Older fleet envelopes can omit these flags.
    public func chatCapabilities() async throws -> (
        supportsDirectConversationSend: Bool, nativeChatTextOnly: Bool,
        supportsNativeBotProfile: Bool, supportsNativeTextFileSend: Bool
    ) {
        struct Response: Decodable {
            let supportsDirectConversationSend: Bool?
            let nativeChatTextOnly: Bool?
            let supportsNativeBotProfile: Bool?
            let supportsNativeTextFileSend: Bool?
        }
        let response = try await send(
            try makeRequest("GET", "/api/bots", query: [URLQueryItem(name: "messages", value: "0")]),
            as: Response.self
        )
        return (response.supportsDirectConversationSend ?? false, response.nativeChatTextOnly ?? false,
                response.supportsNativeBotProfile ?? false, response.supportsNativeTextFileSend ?? false)
    }

    /// Scrollback: the page before a message already held.
    public func messages(threadId: String, before: String? = nil, limit: Int = 50) async throws -> ThreadPage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        return try await send(try makeRequest("GET", "/api/threads/\(threadId)/messages", query: query), as: ThreadPage.self)
    }

    /// A page containing one exact message, for landing on a search hit.
    public func messages(threadId: String, around messageId: String, limit: Int = 50) async throws -> ThreadPage {
        let query = [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "around", value: messageId),
        ]
        return try await send(try makeRequest("GET", "/api/threads/\(threadId)/messages", query: query), as: ThreadPage.self)
    }

    public func search(_ query: String, inThread threadId: String? = nil, limit: Int = 40) async throws -> [SearchHit] {
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        if let threadId { items.append(URLQueryItem(name: "threadId", value: threadId)) }
        return try await send(try makeRequest("GET", "/api/search", query: items), as: SearchResponse.self).hits
    }

    public func export(threadId: String, format: String) async throws -> TranscriptExport {
        let request = try makeRequest(
            "GET",
            "/api/threads/\(threadId)/export",
            query: [URLQueryItem(name: "format", value: format)]
        )
        let (data, response) = try await perform(request)
        try Self.check(response, data)
        let http = response as? HTTPURLResponse
        let fallback = "transcript.\(format == "json" ? "json" : "md")"
        let disposition = http?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let filenamePart = disposition
            .split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.lowercased().hasPrefix("filename=") }
        let filename = filenamePart.map {
            String($0.dropFirst("filename=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        } ?? fallback
        return TranscriptExport(
            data: data,
            filename: filename,
            contentType: http?.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        )
    }

    /// Fetch the active path in its structured format so the Mac can apply
    /// the same readable export projection on either host. Raw hosted data
    /// and the server's filename are never written to disk.
    public func exportConversation(
        for target: MacComposerTarget, botName: String?, expectedLeafID: String? = nil,
        format: NativeConversationTranscriptExport.Format
    ) async throws -> TranscriptExport {
        typealias ExportError = NativeConversationTranscriptExport.ExportError
        let origin: URL
        switch target.address.host {
        case .thisMac(let value), .server(_, _, let value): origin = value
        case .nativeThisMac: throw ExportError.unavailable
        }
        guard ConversationImage.isRouteID(target.threadId) else { throw ExportError.unavailable }
        try Task.checkCancellation()
        var request = try makeRequest("GET", "/api/threads/\(target.threadId)/export",
                                      query: [URLQueryItem(name: "format", value: "json")])
        guard let url = request.url, try HostOrigin(origin.absoluteString).contains(url) else {
            throw SavedHostError.differentOrigin
        }
        request.timeoutInterval = 120
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirectPolicy())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw SavedHostError.differentOrigin }
        guard http.statusCode == 200 else { throw ExportError.unavailable }
        guard http.mimeType == "application/json", http.value(forHTTPHeaderField: "Content-Range") == nil else {
            throw ExportError.incomplete
        }
        let maxBytes = 64 * 1_024 * 1_024
        guard http.expectedContentLength <= Int64(maxBytes) else { throw ExportError.tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maxBytes else { throw ExportError.tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard http.expectedContentLength < 0 || http.expectedContentLength == Int64(data.count) else {
            throw ExportError.incomplete
        }
        return try await NativeConversationTranscriptExport.renderHosted(
            data, threadId: target.threadId, botName: botName, expectedLeafID: expectedLeafID, format: format
        )
    }

    public func instances() async throws -> [Instance] {
        try await instanceList().instances
    }

    /// The roster with the harness's `describedAt` stamp, for callers that order
    /// competing answers.
    public func instanceList() async throws -> InstanceList {
        try await send(try makeRequest("GET", "/api/instances"), as: InstanceList.self)
    }

    /// The commands this bot's engine offers, including compact when it has one.
    public func contextCommands(botId: String, threadId: String, surface: String) async throws -> [ContextMeterMath.Command] {
        struct Wire: Decodable {
            struct Group: Decodable {
                struct Command: Decodable {
                    var id: String
                    var name: String
                    var enabled: Bool
                    var disabledReason: String?
                }
                var commands: [Command]
            }
            var groups: [Group]
        }
        let request = try makeRequest(
            "GET",
            commandsPath(botId),
            query: [
                URLQueryItem(name: "surface", value: surface),
                URLQueryItem(name: "threadId", value: threadId),
            ],
            percentEncodedPath: true
        )
        let menu = try await send(request, as: Wire.self)
        return menu.groups.flatMap { group in
            group.commands.map {
                ContextMeterMath.Command(
                    id: $0.id,
                    name: $0.name,
                    enabled: $0.enabled,
                    disabledReason: $0.disabledReason
                )
            }
        }
    }

    /// Run one command from that menu.  The computer's own sentence is the failure.
    public func runContextCommand(botId: String, id: String, threadId: String, surface: String) async throws {
        struct Body: Encodable {
            var id: String
            var threadId: String
            var surface: String
        }
        try await send(try makeRequest(
            "POST",
            commandsPath(botId),
            encodedBody: Body(id: id, threadId: threadId, surface: surface),
            percentEncodedPath: true
        ))
    }

    /// One path segment.  A slash stays inside the id instead of leaving `/api/bots/`.
    private func commandsPath(_ botId: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let encoded = botId.addingPercentEncoding(withAllowedCharacters: allowed) ?? botId
        return "/api/bots/\(encoded)/commands"
    }

    public func config() async throws -> ConfigStatus {
        try await send(try makeRequest("GET", "/api/config"), as: ConfigStatus.self)
    }

    /// Rooms are renamed through their own route.  /api/config carries API
    /// keys and the sidecar refuses every write to it, which is why the old
    /// call could never succeed from a phone.
    public func updateConversationMode(_ conversationMode: String, mergeThreads: Bool = false) async throws -> ConfigStatus {
        struct ConversationModePatch: Encodable {
            let conversationMode: String
            let mergeThreads: Bool

            enum CodingKeys: String, CodingKey {
                case conversationMode
                case mergeThreads
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(conversationMode, forKey: .conversationMode)
                if mergeThreads {
                    try container.encode(true, forKey: .mergeThreads)
                }
            }
        }
        return try await send(
            try makeRequest(
                "PATCH",
                "/api/conversation-mode",
                encodedBody: ConversationModePatch(conversationMode: conversationMode, mergeThreads: mergeThreads)
            ),
            as: ConfigStatus.self
        )
    }

    /// The order of the sidebar's sections, shared with the phone.  It has
    /// its own narrow route, because /api/config carries the API keys and
    /// the sidecar refuses every write to it.
    public func updateSidebarSectionOrder(_ order: [String]) async throws -> ConfigStatus {
        struct Body: Encodable { let order: [String] }
        return try await send(
            try makeRequest("PATCH", "/api/sidebar-section-order", encodedBody: Body(order: order)),
            as: ConfigStatus.self
        )
    }

    /// How the bot list is ordered, shared with the Mac.  It has its own
    /// narrow route, for the same reason as the section order: the mode
    /// and the manual order are one preference, and neither is a
    /// credential.  Either half may be sent alone.
    public func updateBotListOrder(mode: BotListSortMode?, order: [String]?) async throws -> ConfigStatus {
        struct Body: Encodable {
            let mode: String?
            let order: [String]?

            enum CodingKeys: String, CodingKey { case mode, order }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeIfPresent(mode, forKey: .mode)
                try container.encodeIfPresent(order, forKey: .order)
            }
        }
        return try await send(
            try makeRequest("PATCH", "/api/bot-list-order", encodedBody: Body(mode: mode?.rawValue, order: order)),
            as: ConfigStatus.self
        )
    }

    public func updateBusySendDefault(_ busySendDefault: String) async throws -> ConfigStatus {
        struct Body: Encodable { let busySendDefault: String }
        return try await send(
            try makeRequest("PATCH", "/api/busy-send-default", encodedBody: Body(busySendDefault: busySendDefault)),
            as: ConfigStatus.self
        )
    }

    public func updateTerminology(
        _ terminology: String,
        custom: RoomLabels? = nil
    ) async throws -> ConfigStatus {
        struct TerminologyPatch: Encodable {
            let terminology: String
            let terminologyCustom: RoomLabels?
        }
        return try await send(
            try makeRequest(
                "PATCH",
                "/api/terminology",
                encodedBody: TerminologyPatch(terminology: terminology, terminologyCustom: custom)
            ),
            as: ConfigStatus.self
        )
    }

    /// Show Tool Calls / Summarize Bot Tasks.  Phone-safe narrow route — the
    /// companion refuses writes to `/api/config` because that path also
    /// carries API keys.
    public func updateFeatures(
        showToolCalls: Bool? = nil,
        summarizeToolCalls: Bool? = nil
    ) async throws -> ConfigStatus {
        struct FeaturesBody: Encodable {
            let showToolCalls: Bool?
            let summarizeToolCalls: Bool?

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                if let showToolCalls { try container.encode(showToolCalls, forKey: .showToolCalls) }
                if let summarizeToolCalls { try container.encode(summarizeToolCalls, forKey: .summarizeToolCalls) }
            }

            enum CodingKeys: String, CodingKey {
                case showToolCalls
                case summarizeToolCalls
            }
        }
        return try await send(
            try makeRequest(
                "PATCH",
                "/api/features",
                encodedBody: FeaturesBody(
                    showToolCalls: showToolCalls,
                    summarizeToolCalls: summarizeToolCalls
                )
            ),
            as: ConfigStatus.self
        )
    }

    /// Which speech-to-speech providers this computer can reach, and which
    /// one a call would actually use.
    ///
    /// Booleans and a choice — never a key.  The keys stay on the computer;
    /// this is the phone asking what exists so it can say so honestly instead
    /// of offering a call that cannot start.  A Mac older than the route
    /// answers 404, which `check` turns into an `APIError`.
    public func stsStatus() async throws -> StsStatus {
        try await send(try makeRequest("GET", "/api/sts/status"), as: StsStatus.self)
    }

    /// One short-lived, single-session token for a voice call.
    ///
    /// The permanent provider key never leaves the computer: the harness
    /// mints this from a credential only it holds, which is the same rule the
    /// desktop follows over IPC.  The token is spent opening one realtime
    /// session and is not a credential for anything else.
    ///
    /// The harness throttles this, so a caller that loops answers 429.  That
    /// is a real answer, not an error to retry in a tight loop.
    public func stsToken(provider: String) async throws -> StsSessionToken {
        struct Body: Encodable {
            let provider: String
        }
        return try await send(
            try makeRequest("POST", "/api/sts/token", encodedBody: Body(provider: provider)),
            as: StsSessionToken.self
        )
    }

    /// Room Turn Timeout, in whole minutes.  Same phone-safe pattern as
    /// terminology — never opens `/api/config` to a paired device.
    public func updateRoomTurnTimeout(minutes: Int) async throws -> ConfigStatus {
        struct Body: Encodable {
            let turnTimeoutMinutes: Int
        }
        return try await send(
            try makeRequest(
                "PATCH",
                "/api/room-turn-timeout",
                encodedBody: Body(turnTimeoutMinutes: minutes)
            ),
            as: ConfigStatus.self
        )
    }

    /// Enable Automatic Update Checks.  Same phone-safe pattern as the room
    /// turn timeout: its own route, answering with the full config status,
    /// so `/api/config` stays write-closed to a paired device.  A Mac older
    /// than the route answers 404.
    public func setAutoUpdate(enabled: Bool) async throws -> ConfigStatus {
        struct Body: Encodable {
            let enabled: Bool
        }
        return try await send(
            try makeRequest(
                "PATCH",
                "/api/auto-update",
                encodedBody: Body(enabled: enabled)
            ),
            as: ConfigStatus.self
        )
    }

    /// Reads the shared Local VM status (`GET /api/local-computer`).
    public func fetchLocalVmStatus() async throws -> LocalVmStatus {
        try await send(try makeRequest("GET", "/api/local-computer"), as: LocalVmStatus.self)
    }

    /// Runs a Local VM lifecycle action (`run`, `start`, `stop`, `restart`, or `remove`).
    ///
    /// Each action builds its route from a literal path, so the companion
    /// parity check can match every route this client builds against the
    /// sidecar's allowlist.  An action outside the five the sidecar allows
    /// is refused here instead of building a route nothing answers.
    @discardableResult
    public func performLocalVmAction(_ action: String) async throws -> LocalVmStatus {
        switch action {
        case "run":
            return try await send(try makeRequest("POST", "/api/local-computer/run", body: [:]), as: LocalVmStatus.self)
        case "start":
            return try await send(try makeRequest("POST", "/api/local-computer/start", body: [:]), as: LocalVmStatus.self)
        case "stop":
            return try await send(try makeRequest("POST", "/api/local-computer/stop", body: [:]), as: LocalVmStatus.self)
        case "restart":
            return try await send(try makeRequest("POST", "/api/local-computer/restart", body: [:]), as: LocalVmStatus.self)
        case "remove":
            return try await send(try makeRequest("POST", "/api/local-computer/remove", body: [:]), as: LocalVmStatus.self)
        default:
            throw APIError.transport("That Local VM action is not available from this app.")
        }
    }

    /// Reads the shared Remote / Cloud VM (VPS) status (`GET /api/vps-computer`).
    public func fetchRemoteVmStatus() async throws -> RemoteVmStatus {
        try await send(try makeRequest("GET", "/api/vps-computer"), as: RemoteVmStatus.self)
    }

    /// Runs a Remote / Cloud VM lifecycle action (`provision`, `start`, `stop`, `restart`, or `remove`).
    /// Each action builds its route from a literal path so the companion parity check
    /// matches every route against the sidecar allowlist.
    @discardableResult
    public func performRemoteVmAction(_ action: String) async throws -> RemoteVmStatus {
        switch action {
        case "provision":
            return try await send(try makeRequest("POST", "/api/vps-computer/provision", body: [:]), as: RemoteVmStatus.self)
        case "start":
            return try await send(try makeRequest("POST", "/api/vps-computer/start", body: [:]), as: RemoteVmStatus.self)
        case "stop":
            return try await send(try makeRequest("POST", "/api/vps-computer/stop", body: [:]), as: RemoteVmStatus.self)
        case "restart":
            return try await send(try makeRequest("POST", "/api/vps-computer/restart", body: [:]), as: RemoteVmStatus.self)
        case "remove":
            return try await send(try makeRequest("POST", "/api/vps-computer/remove", body: [:]), as: RemoteVmStatus.self)
        default:
            throw APIError.transport("That Remote VM action is not available from this app.")
        }
    }

    /// Updates `localVm.allowMacSsh` (and optional host alias) through the narrow
    /// companion-safe route without opening `/api/config`.
    public func setMacSsh(enabled: Bool, alias: String? = nil) async throws -> ConfigStatus {
        struct Body: Encodable {
            let allowMacSsh: Bool
            let macSshAlias: String?

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(allowMacSsh, forKey: .allowMacSsh)
                if let macSshAlias {
                    try container.encode(macSshAlias, forKey: .macSshAlias)
                }
            }

            enum CodingKeys: String, CodingKey {
                case allowMacSsh
                case macSshAlias
            }
        }
        return try await send(
            try makeRequest(
                "PATCH",
                "/api/local-computer/mac-ssh",
                encodedBody: Body(allowMacSsh: enabled, macSshAlias: alias)
            ),
            as: ConfigStatus.self
        )
    }

    /// Set All Bots To Default on the Models screen: one call that writes
    /// the chosen places to every bot.  Nothing is stored as a default.  A
    /// bot that cannot take the change (busy, or an empty place before a
    /// chosen fallback) is left alone and named in `skipped`.  Not retried:
    /// it is not idempotent against a bot that changed in between.
    public func applyModelDefaults(
        primary: DefaultModelSlot?,
        fallbacks: [DefaultModelSlot?]
    ) async throws -> ApplyModelDefaultsResult {
        try await send(
            try makeRequest(
                "POST",
                "/api/bots/apply-model-defaults",
                encodedBody: DefaultModelSlots.applyModelDefaultsBody(primary: primary, fallbacks: fallbacks)
            ),
            as: ApplyModelDefaultsResult.self
        )
    }

    /// Profile name + email only.  Skins and avatars stay on the Mac.
    /// Pass only the field(s) that changed; omitted keys leave the sibling
    /// alone so a concurrent Mac edit of the other field is not overwritten.
    public func updateProfile(name: String? = nil, email: String? = nil) async throws -> ConfigStatus {
        struct Body: Encodable {
            let name: String?
            let email: String?

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encodeIfPresent(name, forKey: .name)
                try container.encodeIfPresent(email, forKey: .email)
            }

            enum CodingKeys: String, CodingKey { case name, email }
        }
        return try await send(
            try makeRequest(
                "PATCH",
                "/api/profile",
                encodedBody: Body(name: name, email: email)
            ),
            as: ConfigStatus.self
        )
    }

    public func connectorCatalog() async throws -> ConnectorCatalog {
        try await send(try makeRequest("GET", "/api/connectors/catalog"), as: ConnectorCatalog.self)
    }

    /// Complete account-aware status in one request. This is the inventory
    /// source for the phone; a catalog page is not an account list.
    public func allConnectorStatuses() async throws -> ConnectorStatuses {
        try await send(
            try makeRequest("GET", "/api/connectors/connected"),
            as: ConnectorStatuses.self
        )
    }

    /// The pixels of one screen message.
    public func image(threadId: String, messageId: String, usesCache: Bool = true) async throws -> Data {
        var imageRequest = try makeRequest("GET", "/api/threads/\(threadId)/messages/\(messageId)/image")
        if !usesCache {
            imageRequest.cachePolicy = .reloadIgnoringLocalCacheData
            imageRequest.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        }
        let (data, response) = try await perform(imageRequest)
        try Self.check(response, data)
        return data
    }

    /// Fetch an app-owned avatar with the paired-device bearer token. Custom
    /// avatars never go through `AsyncImage`, which cannot attach that token.
    public func avatar(path: String) async throws -> Data {
        guard Self.validAvatarPath(path) else { throw APIError.badURL }
        let request = try makeRequest("GET", path)
        let (data, response) = try await perform(request)
        try Self.check(response, data)
        return data
    }

    /// Fetch only a generated avatar from an already authenticated, pinned
    /// approval route. Bound the received bytes even without Content-Length.
    public func approvalAvatar(path: String) async throws -> Data {
        guard requiresDirectResponse, Self.validAvatarPath(path) else { throw APIError.badURL }
        return try await boundedImage(path: path, original: false)
    }

    /// Download the original attachment directly, without using the preview cache.
    public func originalImage(for image: ConversationImage) async throws -> Data {
        guard case .attachment(let position, let file) = image.id.origin, position >= 0,
              ConversationImage.isRouteID(image.id.messageID),
              let path = ConversationImage.attachmentFetchPath(file), Self.validAvatarPath(path) else {
            throw APIError.badURL
        }
        return try await boundedImage(path: path, original: true)
    }

    private func boundedImage(path: String, original: Bool) async throws -> Data {
        var request = try makeRequest("GET", path)
        if original { request.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }
        guard let url = request.url, hostOrigin?.contains(url) != false else { throw APIError.badURL }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirectPolicy())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, http.url == url else { throw APIError.badURL }
        try Self.check(http, Data())
        let limit = ChatAttachments.imageMaxBytes
        guard http.statusCode == 200, http.value(forHTTPHeaderField: "Content-Range") == nil,
              http.expectedContentLength <= Int64(limit),
              let mime = http.mimeType, ChatAttachments.isDisplayImageMIME(mime.lowercased()) else { throw APIError.badURL }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw APIError.badURL }
            if data.count.isMultiple(of: 16_384) { try Task.checkCancellation() }
            data.append(byte)
        }
        try Task.checkCancellation()
        if original {
            guard !data.isEmpty, Int64(data.count) == http.expectedContentLength,
                  ChatAttachments.sniffImageMIME(data) == mime.lowercased() else { throw APIError.badURL }
        }
        return data
    }

    private static func validAvatarPath(_ path: String) -> Bool {
        let prefix = "/api/attachments/"
        guard path.hasPrefix(prefix) else { return false }
        let name = path.dropFirst(prefix.count)
        return ChatAttachments.isRenderableImageName(String(name))
    }

    /// Previews and downloads use the same authenticated transcript route.
    /// A denied read never falls back to looking up the basename alone.
    public func documentText(
        for attachment: DocumentFeedbackAttachment, in file: ConversationAttachment
    ) async throws -> String {
        guard file.represents(attachment) else { throw ConversationAttachmentError.unavailable }
        let data = try await readConversationAttachment(file, preview: true, progress: nil)
        return try DocumentFeedbackAttachment.decodeText(data)
    }

    public func conversationAttachment(
        _ file: ConversationAttachment,
        progress: ConversationAttachmentProgressHandler? = nil
    ) async throws -> Data {
        try await readConversationAttachment(file, preview: false, progress: progress)
    }

    /// Fetch only the exact transcript file. Do not follow a redirect with
    /// the device credential or accept a partial download as a complete file.
    private func readConversationAttachment(
        _ file: ConversationAttachment, preview: Bool, progress: ConversationAttachmentProgressHandler?
    ) async throws -> Data {
        var request = try makeRequest("GET", file.fetchPath)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue(file.contentType, forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request, delegate: DocumentFeedbackRedirectPolicy())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse, let expectedURL = request.url?.absoluteString,
              http.url?.absoluteString.utf8.elementsEqual(expectedURL.utf8) == true,
              http.statusCode == 200, http.mimeType?.lowercased() == file.contentType,
              http.value(forHTTPHeaderField: "Content-Range") == nil,
              http.expectedContentLength > 0, http.expectedContentLength <= Int64(ChatAttachments.fileMaxBytes)
        else { throw ConversationAttachmentError.unavailable }
        let size = Int(http.expectedContentLength)
        if preview, size > DocumentFeedbackAttachment.maxBytes { throw DocumentFeedbackError.tooLarge }
        let sampleInterval = max(64 * 1024, size / 100)
        var nextSample = sampleInterval
        try Task.checkCancellation()
        if let progress {
            await progress(0, size)
            try Task.checkCancellation()
        }
        var data = Data()
        data.reserveCapacity(size)
        for try await byte in bytes {
            guard data.count < size else { throw ConversationAttachmentError.unavailable }
            if data.count.isMultiple(of: 16384) { try Task.checkCancellation() }
            data.append(byte)
            // Report the declared size only after the stream ends at that size.
            if let progress, data.count == nextSample, data.count < size {
                try Task.checkCancellation()
                await progress(data.count, size)
                try Task.checkCancellation()
                nextSample += sampleInterval
            }
        }
        try Task.checkCancellation()
        guard data.count == size else { throw ConversationAttachmentError.unavailable }
        await progress?(size, size)
        try Task.checkCancellation()
        return data
    }

    public func voices() async throws -> [Voice] {
        try await send(try makeRequest("GET", "/api/tts/voices"), as: VoiceListResponse.self).voices
    }

    /// The workspace default voice: what every bot without a voice of its
    /// own speaks with.  Its own narrow route, so /api/config (which carries
    /// the voice key) stays closed to writes from a phone.  The harness
    /// refuses a Personal Voice, which belongs to one device.
    public func updateDefaultVoice(_ voiceId: String) async throws -> ConfigStatus {
        struct Body: Encodable {
            let voice: String
        }
        return try await send(
            try makeRequest("PATCH", "/api/tts/default-voice", encodedBody: Body(voice: voiceId)),
            as: ConfigStatus.self
        )
    }

    /// Replace the workspace pronunciation list.  The harness validates it
    /// with the same rules as the Mac (`shared/pronunciations.ts`) and
    /// answers a refusal in words the person can act on.
    public func updatePronunciations(_ list: [Pronunciation]) async throws -> ConfigStatus {
        struct Body: Encodable {
            let pronunciations: [Pronunciation]
        }
        return try await send(
            try makeRequest("PATCH", "/api/tts/pronunciations", encodedBody: Body(pronunciations: list)),
            as: ConfigStatus.self
        )
    }

    public func routines() async throws -> (routines: [Routine], runs: [RoutineRun]) {
        let response = try await send(try makeRequest("GET", "/api/routines"), as: RoutinesResponse.self)
        return (response.routines, response.runs)
    }

    /// Fetch current routine history directly from the selected host.
    public func hostedRoutines() async throws -> (routines: [Routine], runs: [RoutineRun]) {
        var request = try makeRequest("GET", "/api/routines")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await perform(request, followsRedirects: hostOrigin != nil)
        try Self.check(response, data)
        guard (response as? HTTPURLResponse)?.statusCode == 200, let url = response.url,
              hostOrigin?.contains(url) ?? (url == request.url),
              let result = try? JSONDecoder().decode(RoutinesResponse.self, from: data) else {
            throw APIError.transport("The computer sent an unreadable routine history.")
        }
        return (result.routines, result.runs)
    }

    // MARK: - Doing

    /// A blank or omitted name lets the harness choose the bot's default name.
    public func createBot(name: String? = nil) async throws -> Bot {
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let body = name.isEmpty ? nil : ["name": name]
        return try await send(try makeRequest("POST", "/api/bots", body: body), as: CreatedBot.self).bot
    }

    /// The paired-device profile contract is deliberately narrower than the
    /// desktop's general bot PATCH. No execution policy or provider secret can
    /// be reached through this request.
    public func updateProfile(botId: String, patch: BotProfilePatch) async throws -> Bot {
        return try await send(
            try makeRequest("PATCH", "/api/bots/\(botId)/profile", encodedBody: patch),
            as: BotResponse.self
        ).bot
    }

    /// The native capability belongs to the endpoint that advertised it.
    public func updateNativeDisplayProfile(botId: String, patch: BotProfilePatch) async throws -> Bot {
        guard NativeBotProfile.isValidBotId(botId) else { throw APIError.badURL }
        return try await send(
            try makeRequest("PATCH", "/api/bots/\(botId)/profile", encodedBody: patch),
            as: BotResponse.self, followsRedirects: false
        ).bot
    }

    public func updateRoom(id: String, patch: RoomPatch) async throws -> Room {
        struct RoomResponse: Decodable { let group: Room }
        return try await send(
            try makeRequest("PATCH", "/api/groups/\(id)", encodedBody: patch),
            as: RoomResponse.self
        ).group
    }

    public func editHostedRoom(_ room: Room, change: HostedRoomChange, bots: [Bot] = []) async throws -> Room {
        struct Edit: Encodable { let roomEdit: HostedRoomChange.Payload }
        struct Response: Decodable { let group: Room }
        let edit = Edit(roomEdit: try change.payload(for: room, bots: bots))
        let result = try await send(
            try makeRequest("PATCH", "/api/groups/\(room.id)", encodedBody: edit),
            as: Response.self, followsRedirects: false
        )
        guard change.isConfirmed(by: result.group, original: room) else {
            throw APIError.transport("The server didn’t confirm the Room change.")
        }
        return result.group
    }

    public func setRoomMessagePin(id: String, threadId: String, pinnedMessageId: String?, expectedPinnedMessageId: String?) async throws {
        guard BotOrganize.isMessageId(id) else { throw APIError.badURL }
        try await setScopedMessagePin(path: "/api/groups/\(id)/message-pin", threadId: threadId,
                                      pinnedMessageId: pinnedMessageId, expectedPinnedMessageId: expectedPinnedMessageId)
    }

    public func setBotMessagePin(id: String, threadId: String, pinnedMessageId: String?, expectedPinnedMessageId: String?) async throws {
        guard NativeBotProfile.isValidBotId(id) else { throw APIError.badURL }
        try await setScopedMessagePin(path: "/api/bots/\(id)/message-pin", threadId: threadId,
                                      pinnedMessageId: pinnedMessageId, expectedPinnedMessageId: expectedPinnedMessageId)
    }

    private func setScopedMessagePin(
        path: String, threadId: String, pinnedMessageId: String?, expectedPinnedMessageId: String?
    ) async throws {
        guard BotOrganize.isMessageId(threadId),
              pinnedMessageId != nil || expectedPinnedMessageId != nil,
              [pinnedMessageId, expectedPinnedMessageId].compactMap({ $0 }).allSatisfy(BotOrganize.isMessageId)
        else { throw APIError.badURL }
        struct PinUpdate: Encodable {
            let threadId: String
            let pinnedMessageId: String?
            let expectedPinnedMessageId: String?

            private enum CodingKeys: String, CodingKey { case threadId, pinnedMessageId, expectedPinnedMessageId }

            func encode(to encoder: Encoder) throws {
                var body = encoder.container(keyedBy: CodingKeys.self)
                try body.encode(threadId, forKey: .threadId)
                try body.encode(pinnedMessageId, forKey: .pinnedMessageId)
                try body.encode(expectedPinnedMessageId, forKey: .expectedPinnedMessageId)
            }
        }
        struct PinReceipt: Decodable { let ok: Bool }
        let body = PinUpdate(threadId: threadId, pinnedMessageId: pinnedMessageId, expectedPinnedMessageId: expectedPinnedMessageId)
        let receipt = try await send(
            try makeRequest("PATCH", path, encodedBody: body),
            as: PinReceipt.self, followsRedirects: false
        )
        guard receipt.ok else { throw APIError.transport("The computer didn’t confirm the pin change.") }
    }

    /// Archive, Restore, Pin, Mark As Unread, Make Chief Of Staff, Move To
    /// Section and Pin Message, through the desktop's bot PATCH.  The sidecar
    /// refuses any field `BotOrganizePatch` cannot encode, so nothing else
    /// about the bot can change through this call.
    public func organizeBot(id: String, patch: BotOrganizePatch, preserveSectionChief: Bool = false) async throws -> Bot {
        let query = preserveSectionChief ? [URLQueryItem(name: "preserveSectionChief", value: "true")] : []
        return try await send(
            try makeRequest("PATCH", "/api/bots/\(id)", encodedBody: patch, query: query),
            as: BotResponse.self
        ).bot
    }

    /// Delete a bot for good.  The harness stops a running turn, deletes
    /// every task transcript, removes its computers, and turns off its
    /// routines, webhooks and triggers.  It refuses with a sentence (409)
    /// while a Local VM action is running.
    public func deleteBot(id: String) async throws {
        try await send(try makeRequest("DELETE", "/api/bots/\(id)"))
    }

    /// Delete a room and every transcript in it.  Its bots stay.  The harness
    /// refuses with a sentence (409) while the room is working.
    public func deleteRoom(id: String) async throws {
        try await send(try makeRequest("DELETE", "/api/groups/\(id)"))
    }

    /// Persist an avatar and return the app-owned fetch URL.  Chat prompts
    /// must use `uploadChatAttachment` and embed the disk `path` instead —
    /// agents cannot open `/api/attachments/:name`.
    public func uploadAvatar(data: Data, mime: String) async throws -> String {
        let normalized = ChatAttachments.normalizeMIME(mime)
        guard ChatAttachments.isDisplayImageMIME(normalized), data.count <= ChatAttachments.imageMaxBytes else {
            throw APIError.transport("Choose a PNG, JPEG, GIF, or WebP image up to 10 MB.")
        }
        var request = try makeRequest("POST", "/api/attachments")
        request.setValue(normalized, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        let saved = try await send(request, as: AttachmentResponse.self)
        let name = URL(fileURLWithPath: saved.path).lastPathComponent
        guard !name.isEmpty, !name.contains("/") else { throw APIError.transport("The uploaded image could not be used.") }
        return "/api/attachments/\(name)"
    }

    /// Persist a chat file and return the harness disk path.  The prompt
    /// embeds that path in `<attached-image>` / `<attached-file>` tags.
    public func uploadChatAttachment(
        data: Data,
        mime: String,
        filename: String
    ) async throws -> (path: String, mime: String, bytes: Int) {
        // The text MIME already selects the inert .txt store on both routes.
        // Do not forward the original filename or any part of the local path.
        let source = ChatAttachments.isSourceFile(named: filename)
        let normalized = source ? "text/plain" : ChatAttachments.normalizeMIME(mime)
        guard ChatAttachments.isAllowedMIME(normalized) else {
            throw APIError.transport("\(filename) is not a type this chat can send.")
        }
        let ceiling = ChatAttachments.maxBytes(forMIME: normalized)
        guard !data.isEmpty else {
            throw APIError.transport("\(filename) is empty.")
        }
        guard data.count <= ceiling else {
            let megabytes = ceiling / (1_024 * 1_024)
            throw APIError.transport("\(filename) is larger than \(megabytes) MB.")
        }
        var request = try makeRequest("POST", "/api/attachments")
        request.setValue(normalized, forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        if data.count > 2 * 1_024 * 1_024 { request.timeoutInterval = 60 }
        if source {
            let (body, response) = try await perform(request, followsRedirects: false)
            try Self.check(response, body)
            guard let http = response as? HTTPURLResponse, http.statusCode == 201,
                  let requested = request.url?.absoluteString,
                  http.url?.absoluteString.utf8.elementsEqual(requested.utf8) == true,
                  let receipt = try? JSONDecoder().decode(AttachmentResponse.self, from: body),
                  receipt.bytes == data.count, receipt.mime == "text/plain",
                  DocumentFeedbackAttachment.acceptsSourceUpload(path: receipt.path) else {
                throw APIError.transport("The computer could not confirm the uploaded text file.")
            }
            return (receipt.path, receipt.mime, receipt.bytes)
        }
        let saved = try await send(request, as: AttachmentResponse.self, followsRedirects: false)
        guard !saved.path.isEmpty, !saved.path.contains("\0") else {
            throw APIError.transport("The uploaded file could not be used.")
        }
        return (saved.path, saved.mime, saved.bytes)
    }

    /// Hand the APNs device token to the sidecar so a killed app can be woken.
    /// The sidecar stores it per paired device; iOS never sends a push itself.
    public func registerPushToken(_ hex: String) async throws {
        let token = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard token.utf8.count >= 64,
              token.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              })
        else {
            throw APIError.transport("That push token is not usable.")
        }
        try await send(
            try makeRequest("POST", "/api/companion/push-token", body: ["token": token])
        )
    }

    /// Hand the sidecar a Live Activity push token.
    ///
    /// Two kinds exist and they are not interchangeable.  A push-to-start
    /// token is per-device and survives every activity, and it is the only one
    /// that can start an activity while the app is dead; an update token is
    /// minted per activity and rotates, and can only update or end that one.
    /// The sidecar stores them separately for that reason, so the kind has to
    /// travel with the token rather than be inferred.
    public func registerLiveActivityToken(_ hex: String, kind: LiveActivityTokenKind) async throws {
        let token = hex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard token.utf8.count >= 64,
              token.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              })
        else {
            throw APIError.transport("That Live Activity token is not usable.")
        }
        // A redirect must never forward the device's start token.
        try await approvalClient(dialing: connection).send(
            try makeRequest(
                "POST",
                "/api/companion/live-activity-token",
                body: ["token": token, "kind": kind.rawValue]
            )
        )
    }

    /// What the sidecar knows about the APNs sender right now.
    ///
    /// Mirrors `PushSenderHealth` in `companion/src/apns.ts` — counts,
    /// Apple's own status string, and the moment of the last send or
    /// error.  Nothing here is derived from the signing key itself.
    ///
    /// A 404 here means an older sidecar that does not report the route
    /// at all; callers should treat that as "not reported by this
    /// computer" rather than as a health failure.
    public func pushSenderHealth() async throws -> PushSenderHealth {
        try await send(
            try makeRequest("GET", "/api/companion/push-health"),
            as: PushSenderHealth.self
        )
    }

    public func generateAvatar(botId: String, prompt: String) async throws -> Bot {
        var request = try makeRequest(
            "POST", "/api/bots/\(botId)/avatar/generate",
            body: ["prompt": String(prompt.prefix(400))]
        )
        // The server gives its image provider 120 seconds. Leave room for the
        // server to return its bounded timeout error instead of replacing it
        // with the client's normal 20-second transport timeout.
        request.timeoutInterval = 150
        return try await send(
            request,
            as: GeneratedAvatarResponse.self
        ).bot
    }

    /// Ask the computer to voice a reply for `device`.
    ///
    /// `device` makes the harness resolve that device's own voice
    /// (`voiceForDevice`), and the clip GETs must name the same device.
    /// `progressive` makes it answer once the first clip is ready (or with
    /// none, still preparing) instead of after every clip, which a long reply
    /// cannot do inside the companion's 30-second header deadline.  An older
    /// harness ignores both and answers with every clip, which decodes the
    /// same way.  `spans` is always asked for (see `MessageVoice.script`);
    /// an older harness ignores it too.
    public func messageVoice(
        threadId: String,
        messageId: String,
        device: SpeechDevice,
        progressive: Bool
    ) async throws -> MessageVoice {
        guard Self.validVoiceId(threadId), Self.validVoiceId(messageId) else { throw APIError.badURL }
        var request = try makeRequest(
            "POST", "/api/threads/\(threadId)/messages/\(messageId)/audio",
            // `spans` asks for the script kind and, for a reply read as
            // written, the source spans karaoke lines the voice up with.
            body: ["device": device.rawValue, "progressive": progressive, "spans": true]
        )
        // A progressive answer arrives within about 20 seconds.  The long
        // ceiling is for an older harness that still makes every clip first.
        request.timeoutInterval = 150
        return try await send(request, as: MessageVoice.self)
    }

    /// One clip of a reply.  The harness holds the request for up to 15
    /// seconds while that clip is still being made, then answers 425 with
    /// Retry-After, so the timeout leaves room for that wait plus the trip.
    public func voiceClip(threadId: String, messageId: String, index: Int, device: SpeechDevice) async throws -> Data {
        guard Self.validVoiceId(threadId), Self.validVoiceId(messageId), index >= 0 else { throw APIError.badURL }
        var request = try makeRequest(
            "GET", "/api/threads/\(threadId)/messages/\(messageId)/audio/\(index)",
            query: [URLQueryItem(name: "device", value: device.rawValue)]
        )
        request.timeoutInterval = 30
        let (data, response) = try await perform(request)
        try Self.check(response, data)
        return data
    }

    private static func validVoiceId(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }

    public func previewVoice(text: String, voiceId: String) async throws -> Data {
        let request = try makeRequest(
            "POST", "/api/tts/speak",
            body: ["text": String(text.prefix(500)), "voiceId": voiceId]
        )
        let (data, response) = try await perform(request)
        try Self.check(response, data)
        return data
    }

    public func createRoutine(_ input: RoutineInput) async throws -> Routine {
        guard input.schedule.type != .unknown else {
            throw APIError.transport("Choose a supported schedule before saving this routine.")
        }
        return try await send(
            try makeRequest("POST", "/api/routines", body: Self.routineBody(input)),
            as: RoutineResponse.self
        ).routine
    }

    public func updateRoutine(id: String, input: RoutineInput) async throws -> Routine {
        guard input.schedule.type != .unknown else {
            throw APIError.transport("Choose a supported schedule before saving this routine.")
        }
        return try await send(
            try makeRequest("PATCH", "/api/routines/\(id)", body: Self.routineBody(input)),
            as: RoutineResponse.self
        ).routine
    }

    public func setRoutineEnabled(id: String, enabled: Bool) async throws -> Routine {
        try await send(
            try makeRequest("PATCH", "/api/routines/\(id)", body: ["enabled": enabled]),
            as: RoutineResponse.self
        ).routine
    }

    public func runRoutine(id: String) async throws -> RoutineRun {
        try await send(try makeRequest("POST", "/api/routines/\(id)/run"), as: RoutineRunResponse.self).run
    }

    public func deleteRoutine(id: String) async throws {
        try await send(try makeRequest("DELETE", "/api/routines/\(id)"))
    }

    /// Stop a run that is queued, running or waiting.  The harness answers 404
    /// once the run has already settled.
    public func cancelRoutineRun(id: String) async throws -> RoutineRun {
        try await send(try makeRequest("POST", "/api/routine-runs/\(id)/cancel"), as: RoutineRunResponse.self).run
    }

    /// Acknowledge one run.  It keeps its status and error; it just stops
    /// counting toward the unseen-failure badge.
    public func markRoutineRunSeen(id: String) async throws -> RoutineRun {
        try await send(try makeRequest("POST", "/api/routine-runs/\(id)/seen"), as: RoutineRunResponse.self).run
    }

    /// Mark the displayed failed or missed run seen and verify the host's receipt.
    public func acknowledgeHostedRoutineRun(_ run: RoutineRun) async throws -> RoutineRun {
        guard BotOrganize.isMessageId(run.id) else { throw APIError.badURL }
        guard run.needsAcknowledgement else {
            throw APIError.transport("This routine run doesn’t need acknowledgement.")
        }
        let request = try makeRequest("POST", "/api/routine-runs/\(run.id)/seen", body: [:])
        let (data, response) = try await perform(request, followsRedirects: false)
        try Self.check(response, data)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              response.url == request.url,
              let updated = (try? JSONDecoder().decode(RoutineRunResponse.self, from: data))?.run,
              updated.confirmedSeenAt(for: run) != nil else {
            throw APIError.transport("The computer couldn’t confirm that you saw this routine run.")
        }
        return updated
    }

    /// Acknowledge every unseen failure at once.  Returns the runs it marked.
    public func markAllRoutineRunsSeen() async throws -> [RoutineRun] {
        try await send(try makeRequest("POST", "/api/routine-runs/seen"), as: MarkedRoutineRunsResponse.self).runs
    }

    /// The body of a routine save.  It is internal rather than private so the
    /// editor's own tests can hold the form to the bytes the harness reads.
    static func routineBody(_ input: RoutineInput) -> [String: Any] {
        var schedule: [String: Any] = ["type": input.schedule.type.rawValue]
        if let at = input.schedule.at { schedule["at"] = at }
        if let time = input.schedule.time { schedule["time"] = time }
        if let weekdays = input.schedule.weekdays { schedule["weekdays"] = weekdays }
        if let timeZone = input.schedule.timeZone { schedule["timeZone"] = timeZone }
        var body: [String: Any] = [
            "name": input.name, "prompt": input.prompt, "botId": input.botId,
            "runOn": input.runOn, "schedule": schedule, "durationMinutes": input.durationMinutes,
        ]
        if let enabled = input.enabled { body["enabled"] = enabled }
        return body
    }

    /// Make a room. The harness names it after the first member when `name`
    /// is empty, exactly as the desktop's dialog does.
    ///
    /// The first settings travel in this one request.  They used to follow in a
    /// PATCH, so a folder the computer would not let a phone choose (403) left
    /// a half-made room behind.  Sent here, the computer checks them before it
    /// creates anything.
    public func createRoom(
        name: String?,
        memberIds: [String],
        cwd: String? = nil,
        bulletin: String? = nil,
        defaultResponder: GroupResponder? = nil
    ) async throws -> Room {
        let body = Self.roomCreateBody(
            name: name,
            memberIds: memberIds,
            cwd: cwd,
            bulletin: bulletin,
            defaultResponder: defaultResponder
        )
        return try await send(try makeRequest("POST", "/api/groups", body: body), as: CreatedRoom.self).group
    }

    /// The wire body for `createRoom`.  Blank values are left out, so a room
    /// made with nothing to say about a folder or bulletin sends what it
    /// always did.
    static func roomCreateBody(
        name: String?,
        memberIds: [String],
        cwd: String?,
        bulletin: String?,
        defaultResponder: GroupResponder?
    ) -> [String: Any] {
        var body: [String: Any] = ["memberIds": memberIds]
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { body["name"] = name }
        if let cwd, !cwd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["cwd"] = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let bulletin, !bulletin.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["bulletin"] = bulletin.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let defaultResponder {
            var responder: [String: Any] = ["kind": defaultResponder.kind]
            if let botId = defaultResponder.botId { responder["botId"] = botId }
            body["defaultResponder"] = responder
        }
        return body
    }

    @discardableResult
    public func send(
        text: String,
        toBot botId: String,
        threadId: String,
        idempotencyKey: String,
        recording: IncomingRecording? = nil,
        busyDelivery: String? = nil,
        clientNonce: String? = nil,
        retryOnTransportFailure: Bool = true
    ) async throws -> SendMessageResult {
        var body: [String: Any] = ["text": text, "threadId": threadId, "idempotencyKey": idempotencyKey]
        if let clientNonce { body["clientNonce"] = clientNonce }
        if let busyDelivery { body["busyDelivery"] = busyDelivery }
        if let recording {
            body["recording"] = ["path": recording.path, "mime": recording.mime,
                                 "transcript": recording.transcript, "engine": recording.engine]
        }
        return try await sendIdempotent(
            try makeRequest("POST", "/api/bots/\(botId)/messages", body: body),
            as: SendMessageResult.self,
            retryOnTransportFailure: retryOnTransportFailure
        )
    }

    /// Send a paired text file and its prompt in one request to the active bot conversation.
    public func sendNativeTextFile(
        _ file: NativePairedTextFile, text: String, toBot botId: String, threadId: String, idempotencyKey: String
    ) async throws -> SendMessageResult {
        guard BotOrganize.isMessageId(botId), botId.utf8.count <= CompanionFieldLimits.waitIdentifier,
              BotOrganize.isMessageId(threadId), threadId.utf8.count <= CompanionFieldLimits.waitIdentifier,
              idempotencyKey.utf8.count <= 200, ConversationImage.isRouteID(idempotencyKey) else {
            throw APIError.badURL
        }
        guard text.utf8.count <= NativePairedTextFile.maxCaptionBytes else {
            throw NativePairedTextFileInputError.promptTooLong
        }
        guard !text.utf8.contains(0), !text.contains("<attached-"),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NativePairedTextFileInputError.invalidPrompt
        }

        var request = try makeRequest("POST", "/api/bots/\(botId)/send-text-file", body: [
            "text": text, "threadId": threadId, "idempotencyKey": idempotencyKey,
            "textFileBase64": file.data.base64EncodedString(),
        ])
        // Leave room for the HTTP headers within the host's request limit.
        guard let byteCount = request.httpBody?.count, byteCount <= 245_760 else {
            throw NativePairedTextFileInputError.requestTooLarge
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        try Task.checkCancellation()
        let (data, response) = try await perform(request, followsRedirects: false)
        let unconfirmed = APIError.transport("The computer couldn’t confirm delivery of this text file.")
        guard let http = response as? HTTPURLResponse, let received = http.url?.absoluteString,
              let requested = request.url?.absoluteString, received.utf8.elementsEqual(requested.utf8) else {
            throw unconfirmed
        }
        try Self.check(http, data)
        guard http.statusCode == 200,
              let receipt = try? JSONDecoder().decode(SendMessageResult.self, from: data),
              receipt.ok == true, receipt.queued != true, receipt.steered != true,
              receipt.ignored == nil, receipt.queueId == nil,
              receipt.threadId?.utf8.elementsEqual(threadId.utf8) == true,
              receipt.messageId?.utf8.elementsEqual(idempotencyKey.utf8) == true,
              receipt.textFileBytes == file.data.count else { throw unconfirmed }
        return receipt
    }

    /// One attempt against the selected host. A manual retry uses the same
    /// request ID and body while the host still remembers the first receipt.
    public func sendReply(
        text: String, to target: HostedMessageReply, requestID: String
    ) async throws -> SendMessageResult {
        guard UUID(uuidString: requestID) != nil,
              let text = ScopedConversationActions.editedText(text) else { throw APIError.badURL }
        if let room = target.audience {
            struct Selection: Encodable {
                let text, threadId, replyToId, expectedReplyLeafId, idempotencyKey: String
                let expectedMemberIds: [String]
                let expectedResponder: GroupResponder
                let expectedCreatedAt: Double
                let expectedSourceSHA256: String
            }
            struct Reference: Decodable {
                let clientNonce, replyToId: String
            }
            let selection = Selection(
                text: text, threadId: target.threadID, replyToId: target.sourceID,
                expectedReplyLeafId: target.leafID, idempotencyKey: requestID, expectedMemberIds: room.memberIDs,
                expectedResponder: room.responder, expectedCreatedAt: room.createdAt, expectedSourceSHA256: target.sourceSHA256
            )
            let request = try makeRequest("POST", "/api/groups/\(room.id)/messages", encodedBody: ["roomReply": selection])
            try Task.checkCancellation()
            let (data, response) = try await perform(request, followsRedirects: false)
            let unconfirmed = APIError.transport("The computer did not confirm the Room reply.")
            guard let http = response as? HTTPURLResponse, let url = request.url,
                  http.url?.absoluteString.utf8.elementsEqual(url.absoluteString.utf8) == true else { throw unconfirmed }
            if (400...599).contains(http.statusCode) { try Self.check(response, data) }
            guard http.statusCode == 202, let result = try? JSONDecoder().decode(SendMessageResult.self, from: data),
                  let reference = try? JSONDecoder().decode(Reference.self, from: data),
                  reference.clientNonce.utf8.elementsEqual(requestID.utf8),
                  reference.replyToId.utf8.elementsEqual(target.sourceID.utf8),
                  result.ok == true, result.ignored == nil, result.queued != true, result.steered != true,
                  result.queueId == nil, let id = result.messageId, ScopedConversationActions.isID(id),
                  id != target.sourceID, id != target.leafID,
                  result.threadId?.utf8.elementsEqual(target.threadID.utf8) == true else { throw unconfirmed }
            return result
        }
        let request = try makeRequest("POST", "/api/bots/\(target.botID)/messages", body: [
            "text": text, "threadId": target.threadID, "replyToId": target.sourceID,
            "expectedReplyLeafId": target.leafID, "idempotencyKey": requestID
        ])
        try Task.checkCancellation()
        let result = try await send(request, as: SendMessageResult.self, followsRedirects: false)
        guard result.ok == true, result.ignored == nil, result.queued != true, result.steered != true,
              result.threadId.map({ $0.utf8.elementsEqual(target.threadID.utf8) }) ?? true
        else { throw APIError.transport("The computer did not confirm the reply.") }
        return result
    }

    /// The note and exact quote travel through the structured server contract.
    /// A retained thread uses its own endpoint and never switches the active one.
    @discardableResult
    public func sendDocumentFeedback(
        _ comment: DocumentFeedbackComment, to destination: DocumentFeedbackDestination,
        threadID: String, idempotencyKey: String
    ) async throws -> SendMessageResult {
        struct Body: Encodable {
            let text: String
            let threadId: String?
            let idempotencyKey: String
            let fileComments: [DocumentFeedbackComment]
        }
        func isRouteID(_ id: String) -> Bool {
            !id.isEmpty && id.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
        guard isRouteID(threadID) else { throw APIError.badURL }
        let path: String
        let sendsThreadInBody: Bool
        switch destination {
        case .activeBot(let id):
            guard isRouteID(id) else { throw APIError.badURL }
            path = "/api/bots/\(id)/messages"
            sendsThreadInBody = true
        case .retainedBot(let id):
            guard isRouteID(id) else { throw APIError.badURL }
            path = "/api/bots/\(id)/threads/\(threadID)/messages"
            sendsThreadInBody = false
        case .room(let id):
            guard isRouteID(id) else { throw APIError.badURL }
            path = "/api/groups/\(id)/messages"
            sendsThreadInBody = true
        }
        let body = Body(
            text: "Feedback on \(comment.name)", threadId: sendsThreadInBody ? threadID : nil,
            idempotencyKey: idempotencyKey, fileComments: [comment]
        )
        let receipt = try await send(
            try makeRequest("POST", path, encodedBody: body), as: SendMessageResult.self, followsRedirects: false
        )
        guard receipt.ok == true, receipt.ignored == nil,
              receipt.threadId == nil || receipt.threadId == threadID else {
            throw APIError.transport("BotFleet did not confirm the document feedback.")
        }
        return receipt
    }

    /// Sends into one of a bot's other conversations, the conversation on
    /// screen while the bot keeps its active one.  The harness queues it on
    /// that conversation while the bot works (`queued == true` with a
    /// `queueId`), and starts the turn there when the bot is idle, without
    /// moving the bot's active conversation either way.
    @discardableResult
    public func send(
        text: String,
        toBot botId: String,
        otherThread threadId: String,
        idempotencyKey: String,
        clientNonce: String? = nil,
        retryOnTransportFailure: Bool = true
    ) async throws -> SendMessageResult {
        var body: [String: Any] = ["text": text, "idempotencyKey": idempotencyKey]
        if let clientNonce { body["clientNonce"] = clientNonce }
        return try await sendIdempotent(
            try makeRequest("POST", "/api/bots/\(botId)/threads/\(threadId)/messages", body: body),
            as: SendMessageResult.self,
            retryOnTransportFailure: retryOnTransportFailure
        )
    }

    /// Save a recorded WAV as bytes, not as a prompt attachment. The message
    /// send below links the returned path to exactly one conversation row.
    public func uploadRecording(_ data: Data) async throws -> String {
        guard data.count >= 44, data.count <= 25 * 1_024 * 1_024 else {
            throw APIError.transport("Recording must be a WAV smaller than 25 MB.")
        }
        var request = try makeRequest("POST", "/api/attachments")
        request.setValue("audio/wav", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        if data.count > 2 * 1_024 * 1_024 { request.timeoutInterval = 60 }
        let saved = try await send(request, as: AttachmentResponse.self)
        guard saved.mime == "audio/wav", saved.path.hasPrefix("/api/attachments/") else {
            throw APIError.transport("The recording could not be saved.")
        }
        return saved.path
    }

    public func recording(threadId: String, messageId: String) async throws -> Data {
        let request = try makeRequest("GET", "/api/threads/\(threadId)/messages/\(messageId)/recording")
        let (data, response) = try await perform(request)
        try Self.check(response, data)
        return data
    }

    /// The Mac requests only the existing recording on the displayed message.
    /// Stream it with a hard limit and reject redirects, including within a host.
    public func recording(for reference: MacSavedRecording) async throws -> Data {
        let origin: URL
        switch reference.target.address.host {
        case .thisMac(let value), .server(_, _, let value): origin = value
        case .nativeThisMac: throw APIError.badURL
        }
        let path = "/api/threads/\(reference.target.threadId)/messages/\(reference.messageID)/recording"
        var request = try makeRequest("GET", path)
        guard let url = request.url, try HostOrigin(origin.absoluteString).contains(url) else {
            throw SavedHostError.differentOrigin
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (bytes, response) = try await session.bytes(for: request, delegate: NoRedirectPolicy())
        defer { bytes.task.cancel() }
        try Self.check(response, Data())
        let invalid = APIError.transport("The saved recording could not be played.")
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.mimeType == "audio/wav", http.expectedContentLength <= Int64(ChatAttachments.fileMaxBytes) else {
            throw invalid
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < ChatAttachments.fileMaxBytes else { throw invalid }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard MacSavedRecording.isWAV(data) else { throw invalid }
        return data
    }

    private final class NoRedirectPolicy: NSObject, URLSessionDataDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, willCacheResponse proposedResponse: CachedURLResponse,
            completionHandler: @escaping (CachedURLResponse?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    public func reviewRecording(threadId: String, messageId: String, correction: String, comment: String) async throws -> Message {
        guard ConversationImage.isRouteID(threadId), ConversationImage.isRouteID(messageId),
              correction.utf16.count <= PhoneRecordingDraft.limit, comment.utf16.count <= PhoneRecordingDraft.limit
        else { throw APIError.badURL }
        let request = try makeRequest("PATCH", "/api/threads/\(threadId)/messages/\(messageId)/recording-review", body: [
            "correction": correction, "comment": comment,
        ])
        return try await recordingReply(request, messageId: messageId, correction: correction, comment: comment)
    }

    public func reviewRecording(_ draft: PhoneRecordingDraft, conditional: Bool) async throws -> Message {
        guard draft.hasChanges, draft.withinLimit else { throw APIError.badURL }
        if !conditional {
            return try await reviewRecording(threadId: draft.threadID, messageId: draft.messageID,
                                             correction: draft.correction, comment: draft.comment)
        }
        guard let body = draft.scopedRequest else { throw APIError.badURL }
        let path = "/api/threads/\(draft.threadID)/messages/\(draft.messageID)/recording-review"
        let request = try makeRequest("PATCH", path, encodedBody: body)
        let reply = try await recordingReply(request, messageId: draft.messageID,
                                             correction: draft.correction, comment: draft.comment)
        guard draft.verifiedMessage(from: reply, current: reply) != nil else {
            throw APIError.transport("The computer didn’t confirm the original recording.")
        }
        return reply
    }

    private func recordingReply(
        _ original: URLRequest, messageId: String, correction: String, comment: String
    ) async throws -> Message {
        var request = original
        request.cachePolicy = .reloadIgnoringLocalCacheData
        try Task.checkCancellation()
        let (data, response) = try await perform(request, followsRedirects: false)
        try Task.checkCancellation()
        try Self.check(response, data)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == request.url,
              let reply = try? JSONDecoder().decode(MessageResponse.self, from: data).message,
              reply.id.utf8.elementsEqual(messageId.utf8), reply.role == .user, reply.recording != nil,
              reply.recordingReview?.correction?.utf8.elementsEqual(correction.utf8) == true,
              reply.recordingReview?.comment?.utf8.elementsEqual(comment.utf8) == true else {
            throw APIError.transport("The computer didn’t confirm the recording review.")
        }
        return reply
    }

    public func reviewRecording(_ edit: MacRecordingEdit, correction: String, comment: String) async throws -> RecordingReview {
        guard edit.canSave(correction: correction, comment: comment) else {
            throw APIError.transport("Change the correction or comment and keep each within 12,000 characters.")
        }
        let reference = edit.reference
        let path = "/api/threads/\(reference.target.threadId)/messages/\(reference.messageID)/recording-review"
        let body = RecordingEditRequest(recordingEdit: .init(
            expectedAt: edit.expectedAt, expectedPath: reference.recording.path, expectedReview: edit.expectedReview,
            correction: correction, comment: comment
        ))
        var request = try makeRequest("PATCH", path, encodedBody: body)
        guard let origin = edit.origin, let url = request.url, try HostOrigin(origin.absoluteString).contains(url) else {
            throw SavedHostError.differentOrigin
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        try Task.checkCancellation()
        let (data, response) = try await perform(request, followsRedirects: false)
        try Task.checkCancellation()
        try Self.check(response, data)
        guard let http = response as? HTTPURLResponse, http.url == url, http.statusCode == 200,
              let reply = try? JSONDecoder().decode(MessageResponse.self, from: data).message,
              edit.matchesRecording(reply), let review = reply.recordingReview, edit.accepts(review),
              review.correction?.utf8.elementsEqual(correction.utf8) == true,
              review.comment?.utf8.elementsEqual(comment.utf8) == true
        else { throw APIError.transport("The computer didn’t confirm the recording annotation.") }
        return review
    }

    public func cancelQueued(botId: String, queueId: String) async throws {
        struct CancellationReceipt: Decodable {
            let ok: Bool
        }
        let receipt = try await send(
            try makeRequest("DELETE", "/api/bots/\(botId)/queue/\(queueId)"),
            as: CancellationReceipt.self
        )
        guard receipt.ok else { throw APIError.transport("The computer did not confirm the cancellation.") }
    }

    @discardableResult
    public func send(
        text: String,
        toRoom groupId: String,
        threadId: String,
        idempotencyKey: String,
        recording: IncomingRecording? = nil,
        clientNonce: String? = nil,
        retryOnTransportFailure: Bool = true
    ) async throws -> SendMessageResult {
        var body: [String: Any] = ["text": text, "threadId": threadId, "idempotencyKey": idempotencyKey]
        if let clientNonce { body["clientNonce"] = clientNonce }
        if let recording {
            body["recording"] = ["path": recording.path, "mime": recording.mime,
                                 "transcript": recording.transcript, "engine": recording.engine]
        }
        return try await sendIdempotent(
            try makeRequest("POST", "/api/groups/\(groupId)/messages", body: body),
            as: SendMessageResult.self,
            retryOnTransportFailure: retryOnTransportFailure
        )
    }

    /// Answer an approval or a question.
    ///
    /// Addressed by thread rather than by bot on purpose: a request raised
    /// inside a room belongs to whichever member is speaking, and the
    /// harness already knows which that is.
    public func respond(
        threadId: String, requestId: String, behavior: String, message: String? = nil,
        verifiesDelivery: Bool = false
    ) async throws {
        var body: [String: Any] = ["requestId": requestId, "behavior": behavior]
        if let message { body["message"] = message }
        let request = try makeRequest("POST", "/api/threads/\(threadId)/respond", body: body)
        guard verifiesDelivery else {
            try await send(request)
            return
        }

        let (data, response) = try await perform(request)
        try Self.check(response, data)
        // Older hosts send an empty success or omit the delivery outcome.
        guard !data.isEmpty else { return }
        struct Receipt: Decodable {
            let ok: Bool?
            let outcome: String?
            let alreadySettled: Bool?
        }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data) else {
            throw APIError.transport("The computer sent an unreadable answer receipt.")
        }
        if receipt.outcome == "unavailable" {
            throw APIError.transport("The request is no longer open.\u{00A0} Your answer wasn’t delivered.")
        }
        if receipt.alreadySettled == true {
            throw APIError.transport("This request has already been answered.")
        }
        let expected = ["allow": "allowed-once", "deny": "rejected", "answer": "answered"][behavior]
        guard receipt.ok != false, receipt.outcome == nil || receipt.outcome == expected else {
            throw APIError.transport("The computer couldn’t confirm delivery of your answer.")
        }
    }

    /// Absence of the anchor is inconclusive. Only an exact settled row proves closure.
    private func verifyPendingQuestion(_ target: PendingQuestionAnswer) async throws -> PendingQuestionAnswer.Verification {
        guard connection.id.utf8.elementsEqual(target.pairingID) else { return .unverified }
        let threadID = String(decoding: target.threadID, as: UTF8.self)
        let messageID = String(decoding: target.messageID, as: UTF8.self)
        var request = try makeRequest("GET", "/api/threads/\(threadID)/messages", percentEncodedQuery: Self.computerQuery([
            URLQueryItem(name: "around", value: messageID),
            URLQueryItem(name: "limit", value: "1"),
        ]))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await perform(request, followsRedirects: false)
        if (response as? HTTPURLResponse)?.statusCode == 404 { return .unverified }
        try Self.check(response, data)
        return target.verification(in: try JSONDecoder().decode(ThreadPage.self, from: data).messages)
    }

    /// Reread the exact question, then recheck the caller's route before the single write.
    @MainActor
    public func answerPendingQuestion(
        _ target: PendingQuestionAnswer, choice: String, isCurrent: () -> Bool
    ) async throws -> PendingQuestionAnswer.Draft.Phase {
        guard !Task.isCancelled, isCurrent() else { return .unverified }
        let verification = try await verifyPendingQuestion(target)
        guard !Task.isCancelled, isCurrent() else { return .unverified }
        switch verification {
        case .unverified: return .unverified
        case .closed: return .closed
        case .pending: break
        }
        let threadID = String(decoding: target.threadID, as: UTF8.self)
        let requestID = String(decoding: target.requestID, as: UTF8.self)
        // Keep the legacy native body shape. A hosted recipient can check
        // the displayed message again immediately before dispatch.
        let messageID = String(decoding: target.messageID, as: UTF8.self)
        let request = try makeRequest("POST", "/api/threads/\(threadID)/respond", body: [
            "requestId": requestID, "behavior": "answer", "message": choice,
        ], percentEncodedQuery: Self.computerQuery([
            URLQueryItem(name: "expectedQuestionId", value: messageID),
        ]))
        let (data, response) = try await perform(request, followsRedirects: false)
        try Self.check(response, data)
        guard let receipt = try? JSONDecoder().decode(LiveActivityApprovalReceipt.self, from: data),
              LiveActivityApprovalAnswer.answer(choice).confirmed(by: receipt) else { return .unconfirmed }
        return .delivered
    }

    /// A background answer needs a positive receipt before its card disappears.
    public func respondToLiveActivity(_ target: LiveActivityApprovalTarget, answer: LiveActivityApprovalAnswer) async throws -> Bool {
        var body: [String: Any] = ["requestId": target.requestID, "behavior": answer.behavior]
        if let message = answer.message { body["message"] = message }
        let client = approvalClient(dialing: connection)
        // The hosted respond route checks the displayed card before dispatch.
        // Older hosts may ignore this anchor. Keep answer text out of the URL.
        var anchor: String?
        if case .answer = answer, let messageID = target.messageID {
            anchor = Self.computerQuery([URLQueryItem(name: "expectedQuestionId", value: messageID)])
        }
        let receipt = try await client.send(
            try client.makeRequest(
                "POST", "/api/threads/\(target.threadID)/respond", body: body, percentEncodedQuery: anchor
            ),
            as: LiveActivityApprovalReceipt.self, followsRedirects: false
        )
        return answer.confirmed(by: receipt)
    }

    /// Only read-only discovery may fail over. Keep the chosen client for
    /// the preflight and the single POST, even if its response is lost.
    public func routeForBackgroundApproval(_ target: LiveActivityApprovalTarget) async -> CompanionClient? {
        if target.isLocal, !target.matchesPairing(savedConnectionID: connection.id) { return nil }
        return await approvalRoute(remoteDeviceID: target.isLocal ? nil : target.pairingID)
    }

    /// The artwork caller distinguishes rejection of saved credentials from
    /// no matching stamp, so it can revoke the corresponding local stills.
    public func routeForPushedApprovalArtwork(_ target: LiveActivityApprovalTarget) async throws -> CompanionClient? {
        guard !target.isLocal else { return nil }
        return try await authenticatedApprovalRoute(remoteDeviceID: target.pairingID)
    }

    /// Resolve an explicit Open without using the selected host as proof of
    /// ownership. Discovery is read-only and credentials stay with each pairing.
    public static func approvalOpenRoute(deviceID: String, among clients: [CompanionClient]) async -> CompanionClient? {
        guard !deviceID.isEmpty, !deviceID.hasPrefix("local:"), deviceID.utf8.count <= 256,
              !deviceID.utf8.contains(0), (1...2).contains(clients.count) else { return nil }
        return await withTaskGroup(of: CompanionClient?.self) { group in
            for candidate in clients {
                group.addTask { await candidate.approvalRoute(remoteDeviceID: deviceID) }
            }
            var match: CompanionClient?
            for await result in group {
                guard let result else { continue }
                guard match == nil else { return nil }
                match = result
            }
            return Task.isCancelled ? nil : match
        }
    }

    private func approvalRoute(remoteDeviceID: String?) async -> CompanionClient? {
        try? await authenticatedApprovalRoute(remoteDeviceID: remoteDeviceID)
    }

    private func authenticatedApprovalRoute(remoteDeviceID: String?) async throws -> CompanionClient? {
        let routes = connection.automaticEndpoints.compactMap { endpoint -> Connection? in
            guard let route = connection.dialingOwnRoute(endpoint), let url = route.baseURL,
                  hostOrigin?.contains(url) != false else { return nil }
            return route
        }
        guard let first = routes.first, !Task.isCancelled else { return nil }
        let chosen: Connection
        if routes.count == 1 {
            chosen = first
        } else {
            // Probe without credentials, in parallel, respecting the same
            // route consent and security ordering as an ordinary reconnect.
            guard let winner = await Self.firstHealthy(in: routes, session: session, timeout: 2, requiresDirectResponse: true),
                  !Task.isCancelled else { return nil }
            chosen = winner.connection
        }
        let route = approvalClient(dialing: chosen)
        if let remoteDeviceID {
            guard let deviceID = try await route.liveActivityApprovalPairingId(timeout: 2),
                  remoteDeviceID.utf8.elementsEqual(deviceID.utf8)
            else { return nil }
        }
        return Task.isCancelled ? nil : route
    }

    private func approvalClient(dialing chosen: Connection) -> CompanionClient {
        CompanionClient(connection: chosen, token: token, session: session, gateCredential: gateCredential,
                        hostOrigin: hostOrigin, requiresDirectResponse: true)
    }

    /// Identify an APNs card's pairing without changing token registrations.
    public func liveActivityApprovalPairingId(timeout: TimeInterval = 5) async throws -> String? {
        struct Identity: Decodable { let approvalPairingId: String? }
        var request = try makeRequest("GET", "/api/companion/endpoints")
        request.timeoutInterval = timeout
        return try await send(request, as: Identity.self).approvalPairingId
    }

    /// Resolve within this pairing without following a redirect or changing
    /// the app's selected host. When supplied, the bridge endpoint is exact.
    public func routeForMacApprovalLink(at endpoint: CompanionEndpoint? = nil) async -> CompanionClient? {
        guard let token, !token.isEmpty, !Task.isCancelled else { return nil }
        let routes = connection.automaticEndpoints.compactMap { candidate -> Connection? in
            guard endpoint == nil || endpoint == candidate,
                  let route = connection.dialingOwnRoute(candidate), let url = route.baseURL,
                  hostOrigin?.contains(url) != false else { return nil }
            return route
        }
        guard let first = routes.first else { return nil }
        if routes.count == 1 { return approvalClient(dialing: first) }
        guard let winner = await Self.firstHealthy(in: routes, session: session, timeout: 2, requiresDirectResponse: true),
              !Task.isCancelled else { return nil }
        return approvalClient(dialing: winner.connection)
    }

    /// Read or change this authenticated device's link at its exact origin.
    /// Never surface response bodies in errors because an enable receipt can
    /// contain an enrollment proof.
    public func macApprovalLink(_ change: MacApprovalLink.Change? = nil) async throws -> MacApprovalLink.Reply {
        guard let token, !token.isEmpty else { throw MacApprovalLink.Failure.unavailable }
        let client = approvalClient(dialing: connection)
        let path = "/api/companion/mac-approval-link"
        var request: URLRequest
        if let change {
            request = try client.makeRequest("POST", path, encodedBody: change)
        } else {
            request = try client.makeRequest("GET", path)
        }
        request.timeoutInterval = 5
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await client.perform(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw MacApprovalLink.Failure.unavailable }
        guard http.mimeType == "application/json", data.count <= 4_096,
              let reply = try? JSONDecoder().decode(MacApprovalLink.Reply.self, from: data) else {
            throw MacApprovalLink.Failure.invalidReceipt
        }
        return reply
    }

    /// Allow every permission request waiting in a thread (the desktop's
    /// "Approve All").  Returns how many the harness approved, which can be
    /// fewer than the card count the phone showed when one was answered
    /// somewhere else in the meantime.
    @discardableResult
    public func approveAll(threadId: String) async throws -> Int {
        let response = try await send(
            try makeRequest("POST", "/api/threads/\(threadId)/approve-all"),
            as: ApproveAllResponse.self
        )
        return response.approvedCount ?? 0
    }

    /// Starts one more account authorization for a toolkit. Revocation is
    /// intentionally absent: the paired-device boundary keeps that on the Mac.
    public func authorizeConnector(slug: String, alias: String?) async throws -> URL {
        guard Self.validConnectorSlug(slug) else { throw APIError.badURL }
        let trimmed = alias?.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: [String: String]?
        if let trimmed, !trimmed.isEmpty {
            body = ["alias": trimmed]
        } else {
            body = nil
        }
        let response = try await send(
            try makeRequest("POST", "/api/connectors/\(slug)/authorize", body: body),
            as: ConnectorAuthorizationResponse.self
        )
        guard let url = URL(string: response.url),
              url.scheme == "https",
              url.host != nil
        else { throw APIError.badURL }
        return url
    }

    /// Detach one connected account.
    ///
    /// The account id is validated here for the same reason the slug is: the
    /// companion's allowlist matches the harness's own charset, and a value
    /// outside it should fail as a bad request rather than as a puzzling 404
    /// from a route that refused to match.
    public func removeConnectorAccount(slug: String, accountId: String) async throws {
        guard Self.validConnectorSlug(slug), Self.validAccountId(accountId) else { throw APIError.badURL }
        try await send(try makeRequest("DELETE", "/api/connectors/\(slug)/accounts/\(accountId)"))
    }

    /// Matches the harness's `[A-Za-z0-9][A-Za-z0-9_-]{0,127}` account id.
    private static func validAccountId(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard (1...128).contains(bytes.count) else { return false }
        func alnum(_ b: UInt8) -> Bool {
            (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b)
        }
        guard alnum(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { alnum($0) || $0 == 95 || $0 == 45 }
    }

    /// Matches the companion's `[\w-]+` toolkit route component. JavaScript
    /// `\w` is ASCII here; Unicode letters must not become a confusing 404.
    private static func validConnectorSlug(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) ||
                (97...122).contains($0) || $0 == 95 || $0 == 45
        }
    }

    public func toggleReaction(threadId: String, messageId: String, emoji: String) async throws -> Message {
        try await send(
            try makeRequest(
                "POST",
                "/api/threads/\(threadId)/messages/\(messageId)/reactions",
                body: ["emoji": emoji]
            ),
            as: MessageResponse.self
        ).message
    }

    public func edit(botId: String, messageId: String, text: String) async throws {
        try await send(try makeRequest("POST", "/api/bots/\(botId)/messages/\(messageId)/edit", body: ["text": text]))
    }

    public func setActiveBranch(botId: String, messageId: String) async throws -> String {
        try await send(
            try makeRequest("POST", "/api/bots/\(botId)/active-branch", body: ["messageId": messageId]),
            as: ActiveBranchResponse.self
        ).activeLeafId
    }

    public func runScopedConversationAction(
        _ action: ScopedConversationActions.Action, botID: String, threadID: String,
        expectedLeafID: String, requestID: UUID, text: String? = nil
    ) async throws -> String {
        guard [botID, threadID, expectedLeafID, action.sourceID, action.anchorID].allSatisfy(ScopedConversationActions.isID)
        else { throw APIError.badURL }
        let edited: String?
        if action.kind == .edit {
            guard action.anchorID == action.sourceID, let text,
                  let valid = ScopedConversationActions.editedText(text) else {
                throw APIError.transport("Enter a plain-text message of up to 64 KiB.")
            }
            edited = valid
        } else {
            guard text == nil else { throw APIError.transport("A retry uses the original message.") }
            edited = nil
        }
        let body = ScopedConversationActions.RerunBody(scope: .init(
            threadId: threadID, expectedActiveLeafId: expectedLeafID,
            requestId: requestID.uuidString.lowercased(), action: action.kind, anchorMessageId: action.anchorID, text: edited
        ))
        let request = try makeRequest("POST", "/api/bots/\(botID)/messages/\(action.sourceID)/edit", encodedBody: body)
        return try await scopedConversationReceipt(request, threadID: threadID, leaf: expectedLeafID, startsTurn: true)
    }

    public func setScopedActiveBranch(
        botID: String, threadID: String, expectedLeafID: String, messageID: String, requestID: UUID
    ) async throws -> String {
        guard [botID, threadID, expectedLeafID, messageID].allSatisfy(ScopedConversationActions.isID)
        else { throw APIError.badURL }
        let body = ScopedConversationActions.VersionBody(scope: .init(
            threadId: threadID, expectedActiveLeafId: expectedLeafID,
            requestId: requestID.uuidString.lowercased(), messageId: messageID
        ))
        let request = try makeRequest("POST", "/api/bots/\(botID)/active-branch", encodedBody: body)
        return try await scopedConversationReceipt(request, threadID: threadID, leaf: expectedLeafID, startsTurn: false)
    }

    private func scopedConversationReceipt(
        _ request: URLRequest, threadID: String, leaf: String, startsTurn: Bool
    ) async throws -> String {
        let (data, response) = try await perform(request, followsRedirects: false)
        try Self.check(response, data)
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              http.statusCode == (startsTurn ? 202 : 200),
              let receipt = try? JSONDecoder().decode(ScopedConversationActions.Receipt.self, from: data),
              let confirmed = receipt.confirmedLeaf(for: threadID, previousLeaf: leaf, startsTurn: startsTurn)
        else { throw APIError.transport("The computer didn’t confirm the conversation change.") }
        return confirmed
    }

    public func createTask(botId: String, title: String? = nil) async throws -> Bot {
        var body: [String: Any] = [:]
        if let title, !title.isEmpty { body["title"] = title }
        return try await send(try makeRequest("POST", "/api/bots/\(botId)/tasks", body: body), as: BotResponse.self).bot
    }

    public func switchTask(botId: String, threadId: String) async throws -> Bot {
        try await send(try makeRequest("POST", "/api/bots/\(botId)/tasks/\(threadId)"), as: BotResponse.self).bot
    }

    public func renameTask(botId: String, threadId: String, title: String) async throws {
        try await send(try makeRequest("PATCH", "/api/bots/\(botId)/tasks/\(threadId)", body: ["title": title]))
    }

    /// Put one thread to sleep, or wake it: `0` sleeps until the thread's
    /// next activity, a timestamp in epoch milliseconds until that moment,
    /// and nil wakes it now.
    ///
    /// Waking travels as JSON `null`, not as an omitted field — the harness
    /// reads an absent key as "leave the snooze alone", which is what lets a
    /// rename on the same route not disturb one.  `NSNull()` is how that
    /// null survives `JSONSerialization`.
    public func snoozeTask(botId: String, threadId: String, snoozedUntil: Double?) async throws {
        try await send(try makeRequest(
            "PATCH",
            "/api/bots/\(botId)/tasks/\(threadId)",
            body: ["snoozedUntil": snoozedUntil ?? NSNull()]
        ))
    }

    /// Put one thread away, or bring it back: `archived: true` hides the
    /// conversation from the active list and `archived: false` brings it
    /// back.  Archiving never stops a thread, and a thread that is
    /// running right now refuses with the harness's own sentence.
    /// Unarchiving is always allowed.
    public func archiveTask(botId: String, threadId: String, archived: Bool) async throws -> BotTask {
        let reply = try await send(
            try makeRequest("PATCH", "/api/bots/\(botId)/tasks/\(threadId)", body: ["archived": archived]),
            as: TaskResponse.self
        ).task
        guard reply.threadId == threadId, (reply.archivedAt != nil) == archived else {
            throw APIError.transport("The host did not confirm the requested archive change.")
        }
        return reply
    }

    /// Set one thread's own model selection, or clear it back to the bot's
    /// with nil.  The harness validates the selection against the thread's
    /// chain the same way it validates the bot editor's, and the change
    /// applies from the thread's next turn.  Clearing travels as JSON
    /// `null`, not as an omitted field, for the same reason waking a snooze
    /// does.
    public func updateTaskModelSelection(botId: String, threadId: String, selection: ModelSelection?) async throws -> BotTask {
        let body: [String: Any]
        if let selection {
            let data = try JSONEncoder().encode(selection)
            body = ["modelSelection": try JSONSerialization.jsonObject(with: data)]
        } else {
            body = ["modelSelection": NSNull()]
        }
        return try await send(
            try makeRequest("PATCH", "/api/bots/\(botId)/tasks/\(threadId)", body: body),
            as: TaskResponse.self
        ).task
    }

    public func deleteTask(botId: String, threadId: String) async throws -> Bot {
        try await send(try makeRequest("DELETE", "/api/bots/\(botId)/tasks/\(threadId)"), as: BotResponse.self).bot
    }

    // MARK: - Room tasks
    //
    // A channel's separate conversations.  The route answers each of create,
    // switch and delete with the room as it now stands, transcript included.

    public func createRoomTask(roomId: String, title: String? = nil) async throws -> Room {
        var body: [String: Any] = [:]
        if let title, !title.isEmpty { body["title"] = title }
        return try await send(
            try makeRequest("POST", "/api/groups/\(roomId)/tasks", body: body),
            as: CreatedRoom.self
        ).group
    }

    public func switchRoomTask(roomId: String, threadId: String) async throws -> Room {
        try await send(
            try makeRequest("POST", "/api/groups/\(roomId)/tasks/\(threadId)"),
            as: CreatedRoom.self
        ).group
    }

    public func renameRoomTask(roomId: String, threadId: String, title: String) async throws {
        try await send(try makeRequest("PATCH", "/api/groups/\(roomId)/tasks/\(threadId)", body: ["title": title]))
    }

    public func deleteRoomTask(roomId: String, threadId: String) async throws -> Room {
        try await send(
            try makeRequest("DELETE", "/api/groups/\(roomId)/tasks/\(threadId)"),
            as: CreatedRoom.self
        ).group
    }

    /// Stops whatever the bot is doing, without naming a conversation.
    ///
    /// The host refuses a thread-scoped interrupt while the bot's turn is
    /// running in another conversation, so a queued message waiting in a
    /// conversation the window is only reading cannot drain its queue that
    /// way;  the desktop app asks without a thread and the queue drains.
    public func interrupt(botId: String) async throws {
        try await send(try makeRequest("POST", "/api/bots/\(botId)/interrupt"))
    }

    public func interrupt(botId: String, threadId: String) async throws {
        try await send(try makeRequest(
            "POST",
            "/api/bots/\(botId)/interrupt",
            body: ["threadId": threadId]
        ))
    }

    public func interrupt(groupId: String, threadId: String) async throws {
        try await send(try makeRequest(
            "POST",
            "/api/groups/\(groupId)/interrupt",
            body: ["threadId": threadId]
        ))
    }

    public func compactBot(botId: String) async throws {
        try await send(try makeRequest("POST", "/api/bots/\(botId)/compact"))
    }

    public func clearBotCompaction(botId: String) async throws {
        try await send(try makeRequest("POST", "/api/bots/\(botId)/compact/clear"))
    }

    /// Stops the captured bot turn so its queue can drain in order.
    public func stopTurnForQueuedMessages(_ target: MacQueuedThreadStopTarget) async throws {
        struct StopReceipt: Decodable {
            let ok: Bool
            let stopped: Bool
            let refused: Bool
        }
        let conversation = target.conversation
        guard case .bot(let id) = conversation.destination else {
            throw APIError.transport("Stopping for queued messages is available for bot conversations.")
        }
        // Hosts that only accept a string threadId refuse this object before stopping.
        let thread: [String: Any] = ["id": conversation.threadId, "expectedQueueIds": target.queueIDs]
        let receipt = try await send(
            try makeRequest("POST", "/api/bots/\(id)/interrupt", body: ["threadId": thread]),
            as: StopReceipt.self
        )
        guard receipt.ok, receipt.stopped, !receipt.refused else {
            throw APIError.transport("The computer did not confirm stopping the turn.")
        }
    }

    /// Mint a fresh interactive viewer for an existing cloud computer. The
    /// response URL is a bearer credential: the caller presents it directly
    /// and never stores it. The sidecar additionally requires this paired
    /// device's cloud-desktop capability to be enabled on the Mac.
    public func cloudDesktop(botId: String) async throws -> CloudDesktopSession {
        try await send(
            try makeRequest("POST", "/api/bots/\(botId)/computer/join"),
            as: CloudDesktopSession.self
        )
    }

    public func markRead(botId: String, nativeThreadId: String? = nil) async throws {
        guard let nativeThreadId else {
            try await send(try makeRequest("POST", "/api/bots/\(botId)/read"))
            return
        }
        guard NativeBotProfile.isValidBotId(botId), !nativeThreadId.isEmpty else { throw APIError.badURL }
        struct ReadReceipt: Decodable { let ok: Bool }
        let receipt = try await send(
            try makeRequest("POST", "/api/bots/\(botId)/read", body: ["threadId": nativeThreadId]),
            as: ReadReceipt.self, followsRedirects: false
        )
        guard receipt.ok else { throw APIError.transport("The Mac didn’t confirm the read receipt.") }
    }

    public func markRead(roomId: String) async throws {
        try await send(try makeRequest("POST", "/api/groups/\(roomId)/read"))
    }

    // MARK: - Mac desktop

    /// Ask the paired Mac to open or bring to front the BotFleet desktop app.
    public func openDesktopApp() async throws {
        try await send(try makeRequest("POST", "/api/desktop/open", body: [:]))
    }

    // MARK: - Mac update

    /// The paired Mac's current update status: installed build, anything
    /// newer on `origin/main`, and the last transaction's outcome.
    public func updateStatus() async throws -> MacUpdateStatus {
        try await send(try makeRequest("GET", "/api/update/status"), as: MacUpdateStatus.self)
    }

    /// Ask the harness to look again right now rather than waiting for
    /// whatever cadence it checks on its own.
    ///
    /// The harness's authorization for this route is either the desktop's
    /// own owner credential or a plain JSON content type — proof the request
    /// is not a hostile page's cross-origin form submission, since a form
    /// cannot set `content-type: application/json` without tripping a
    /// preflight this server never answers.  `body: [:]` is what makes
    /// `makeRequest` send that header; an empty object is all the harness
    /// needs to see.
    ///
    /// A check that could not reach the update source answers 502 with the
    /// reason and the status it would have returned anyway, and that is a
    /// failure rather than "nothing new": the Mac's `origin/main` ref is
    /// still whatever the last good fetch left behind, so the comparison
    /// this returns would otherwise pass off a week-old answer as one the
    /// person just asked for.  `MacUpdateCheckFailure` carries both halves,
    /// the same way `runUpdate()`'s 409 does.
    public func checkForUpdates() async throws -> MacUpdateStatus {
        let request = try makeRequest("POST", "/api/update/check", body: [:])
        let (data, response) = try await perform(request)
        if let http = response as? HTTPURLResponse, http.statusCode == 502,
           let failure = try? JSONDecoder().decode(MacUpdateCheckFailureBody.self, from: data) {
            throw MacUpdateCheckFailure(message: failure.error, status: failure.status)
        }
        try Self.check(response, data)
        do {
            return try JSONDecoder().decode(MacUpdateStatus.self, from: data)
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    /// Start installing the available update.  The harness answers 202 with
    /// the run it just started, or 409 with why it refused — a run already
    /// in progress, or one of `capabilities.reasons`.  Both bodies carry a
    /// full `MacUpdateStatus`, so this hands it back either way rather than
    /// making the caller re-fetch just to find out what changed: a success
    /// throws nothing and returns it on `MacUpdateRunStarted`, a refusal
    /// throws `MacUpdateRunRefusal` carrying both the reason and the status.
    /// Anything else (401 unpaired, 5xx, an unreadable body) falls through
    /// to the ordinary `APIError` path every other write on this client uses.
    public func runUpdate() async throws -> MacUpdateRunStarted {
        let request = try makeRequest("POST", "/api/update/run", body: [:])
        let (data, response) = try await perform(request)
        if let http = response as? HTTPURLResponse, http.statusCode == 409,
           let refusal = try? JSONDecoder().decode(MacUpdateRunRefusalBody.self, from: data) {
            throw MacUpdateRunRefusal(message: refusal.error, status: refusal.status)
        }
        try Self.check(response, data)
        do {
            return try JSONDecoder().decode(MacUpdateRunStarted.self, from: data)
        } catch {
            throw APIError.transport("The computer sent something this app couldn't read.")
        }
    }

    // MARK: - Background jobs

    /// Every job the harness knows; the screen sorts for display.  A job the
    /// phone cannot read is left out rather than failing the list.
    public func jobs(
        followsRedirects: Bool = true, requiringStopAcknowledgement: Bool = false
    ) async throws -> [JobSnapshot] {
        var request = try makeRequest("GET", "/api/jobs")
        let allowsRedirects = followsRedirects && !requiringStopAcknowledgement
        if !allowsRedirects { request.cachePolicy = .reloadIgnoringLocalCacheData }
        if requiringStopAcknowledgement { request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control") }
        let result = try await send(request, as: JobListResponse.self, followsRedirects: allowsRedirects)
        guard !requiringStopAcknowledgement || result.supportsConfirmedStop else {
            throw APIError.transport("This computer doesn’t support confirmed job stops.")
        }
        return result.jobs
    }

    /// The newest bytes of one job's log (the harness's default 64 KB).
    /// Output is never on a frame, so it is read here, on demand.
    public func jobOutput(id: String, followsRedirects: Bool = true) async throws -> JobOutputResponse {
        try await send(
            try makeRequest("GET", "/api/jobs/\(id)/output"), as: JobOutputResponse.self, followsRedirects: followsRedirects
        )
    }

    /// Ask the host once to stop the job shown in the Mac confirmation.
    /// The receipt acknowledges the request.  The jobs stream reports when the job ends.
    public func requestHostedJobStop(_ job: JobSnapshot) async throws {
        struct Receipt: Decodable {
            let accepted: Bool
            let job: MacJobStopIdentity
        }

        guard MacJobOutputTarget.validJobID(job.id) else { throw APIError.badURL }
        let expected = MacJobStopIdentity(job)
        let request = try makeRequest("POST", "/api/jobs/\(job.id)/stop", encodedBody: ["expectedJob": expected])
        try Task.checkCancellation()
        let (data, response) = try await perform(request, followsRedirects: false)
        try Self.check(response, data)
        guard (response as? HTTPURLResponse)?.statusCode == 202,
              let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.accepted,
              receipt.job == expected else {
            throw APIError.transport("The computer couldn’t confirm the request to stop this job.")
        }
    }

    /// The owner's Stop: the job gets SIGTERM, then SIGKILL after five
    /// seconds, and the bot is told on its next turn without being woken.
    /// Answered at once; the next `jobs` frame shows `stopping`, then
    /// `killed`.  A job that already ended answers 409, which is the outcome
    /// asked for, so it is not an error here.  `body: [:]` sends the JSON
    /// content type every other bodyless write on this client sends.
    public func stopJob(id: String) async throws {
        do {
            try await send(try makeRequest("POST", "/api/jobs/\(id)/stop", body: [:]))
        } catch let error as APIError where error.isConflict {
            return
        }
    }

    /// Stop every running job of one conversation.
    public func stopAllJobs(threadId: String) async throws {
        do {
            try await send(try makeRequest("POST", "/api/jobs/stop", body: ["threadId": threadId]))
        } catch let error as APIError where error.isConflict {
            // Nothing left to stop is the outcome asked for, the same as
            // `stopJob(id:)`.
            return
        }
    }

    // MARK: - Usage and cost

    /// Quota windows, rolling per-engine spend and the engines being held.
    public func quotas() async throws -> QuotasSnapshot {
        try await send(try makeRequest("GET", "/api/quotas"), as: QuotasSnapshot.self)
    }

    /// The speech provider's character counts.
    public func speechUsage() async throws -> SpeechUsage {
        try await send(try makeRequest("GET", "/api/tts/usage"), as: SpeechUsage.self)
    }

    // MARK: - Shared memory

    /// Whether the recall corpus bots search is reachable.  Read-only.
    public func sharedMemoryStatus() async throws -> SharedMemoryStatus {
        try await send(try makeRequest("GET", "/api/qdrant/status"), as: SharedMemoryStatus.self)
    }

    // MARK: - Skills

    #if os(macOS)
    /// A paired connection must never be given a path on this computer,
    /// even if a saved route points back to loopback.
    public var canImportLocalSkillFolder: Bool {
        guard token == nil, gateCredential == nil, connection.pairedHostKind == nil,
              connection.bridge == nil, let base = connection.baseURL, base.scheme == "http",
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              let address = base.host, hostOrigin?.contains(base) != false else { return false }
        let host = Connection.urlHost(address)
        return (host == "127.0.0.1" || host == "[::1]") && host == connection.host
    }
    #endif

    /// A bot's imported skills.
    public func botSkills(botId: String) async throws -> SkillsResponse {
        try await send(try makeRequest("GET", "/api/bots/\(botId)/skills"), as: SkillsResponse.self)
    }

    /// One skill's SKILL.md, which a person reads before enabling it.
    public func skillText(botId: String, name: String) async throws -> String {
        try await send(
            try makeRequest("GET", "/api/bots/\(botId)/skills/\(name)"),
            as: SkillTextResponse.self
        ).text
    }

    /// Turn one skill on or off.  The only write the phone has on skills:
    /// importing reads a folder off the computer's disk, and stays there.
    public func setSkillEnabled(botId: String, name: String, enabled: Bool) async throws -> SkillListing {
        try await send(
            try makeRequest("PATCH", "/api/bots/\(botId)/skills/\(name)", body: ["enabled": enabled]),
            as: SkillResponse.self
        ).skill
    }

    // MARK: - Events

    /// A session for a connection that is meant to stay open for hours.
    ///
    /// `timeoutIntervalForRequest` is the *idle* timeout — the gap between
    /// bytes, not the lifetime of the request — so 90s is comfortably above
    /// the harness's 25-second keepalive comment while still noticing a
    /// connection that genuinely died.
    ///
    /// Emphatically NOT `request.timeoutInterval = .greatestFiniteMagnitude`,
    /// which is what this used to be. It reads like "never time out", but
    /// URLSession turns a timeout into a deadline by adding it to the current
    /// time, and 1.8e308 does not survive that arithmetic: the request opens
    /// and then never delivers a byte. The stream appeared to hang forever
    /// with no error to show for it.
    private static let streaming: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 90
        configuration.waitsForConnectivity = true
        // no caching for an event stream — it would only ever be wrong
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    /// The event stream, resuming from `cursor` when there is one.
    ///
    /// `screens` defaults off, and should stay off unless something is
    /// actually showing them: the harness pushes a base64 desktop capture
    /// every few seconds to every client that asks, which is a poor thing to
    /// send a phone on cellular.  The computer panel turns it on for exactly
    /// as long as it is open and names the watched bot.  The stream resumes
    /// from its cursor after the reconnect, so nothing is missed.
    public func events(since cursor: String?, screens: Bool = false, screenBotIds: [String] = []) throws -> AsyncThrowingStream<StreamFrame, Error> {
        var query = [URLQueryItem(name: "screens", value: screens ? "on" : "off")]
        if screens { query += screenBotIds.map { URLQueryItem(name: "botId", value: $0) } }
        if let cursor { query.append(URLQueryItem(name: "since", value: cursor)) }
        var streamRequest = try makeRequest("GET", "/api/events", query: query)
        streamRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        // `makeRequest` stamps every request with the 20 seconds that suit a
        // call-and-answer API, and a per-request timeout *overrides* the
        // session's `timeoutIntervalForRequest` rather than deferring to it —
        // so the 90 seconds configured just above was never in effect here.
        // The harness sends a keepalive comment every 25 seconds, which is
        // already past 20: a stream with nothing to say would time out on its
        // first quiet gap and reconnect, forever, looking like a flaky network
        // rather than a number in the wrong place.
        streamRequest.timeoutInterval = 90
        if let hostOrigin, streamRequest.url.map(hostOrigin.contains) != true { throw SavedHostError.differentOrigin }
        return eventStream(request: streamRequest, session: Self.streaming, delegate: hostOrigin.map { HostOriginRedirectPolicy(origin: $0) })
    }
}
