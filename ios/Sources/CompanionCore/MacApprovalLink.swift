import Foundation

/// Coordinates the two independently authenticated sides of an opt-in link.
/// Only the status survives an operation. The enrollment proof stays on the wire.
public enum MacApprovalLink {
    public enum Status: Equatable, Sendable {
        case unchecked, disabled, enabled, incomplete, unavailable
    }

    public enum TokenKind: String, Encodable, Sendable {
        case alert
        case pushToStart = "push-to-start"
    }

    public enum Change: Encodable, Sendable {
        case enableMac(bridgeOrigin: String, tokenKind: TokenKind)
        case enableBridge(macDeviceID: String, grantHash: String, deviceProof: String)
        case disable

        private enum CodingKeys: String, CodingKey {
            case enabled, bridgeOrigin, tokenKind, grantHash, deviceProof
            case macDeviceID = "macDeviceId"
        }

        public func encode(to encoder: Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .enableMac(let origin, let kind):
                try fields.encode(true, forKey: .enabled)
                try fields.encode(origin, forKey: .bridgeOrigin)
                try fields.encode(kind, forKey: .tokenKind)
            case .enableBridge(let deviceID, let hash, let proof):
                try fields.encode(true, forKey: .enabled)
                try fields.encode(deviceID, forKey: .macDeviceID)
                try fields.encode(hash, forKey: .grantHash)
                try fields.encode(proof, forKey: .deviceProof)
            case .disable:
                try fields.encode(false, forKey: .enabled)
            }
        }
    }

    public struct Reply: Decodable, Sendable {
        fileprivate let enabled: Bool
        fileprivate let macDeviceId: String?
        fileprivate let grantHash: String?
        fileprivate let bridgeOrigin: String?
        fileprivate let deviceProof: String?

        fileprivate var confirmsDisabled: Bool {
            !enabled && macDeviceId == nil && grantHash == nil && bridgeOrigin == nil && deviceProof == nil
        }

        fileprivate var identity: Identity? {
            guard enabled, let macDeviceId, macDeviceId.utf8.count <= 256,
                  ConversationImage.isRouteID(macDeviceId), let grantHash, MacApprovalLink.isHash(grantHash)
            else { return nil }
            return Identity(macDeviceID: macDeviceId, grantHash: grantHash)
        }
    }

    fileprivate struct Identity: Equatable {
        let macDeviceID: String
        let grantHash: String
    }

    public typealias Endpoint = @Sendable (Change?) async throws -> Reply

    public struct Hosts: Sendable {
        let mac: Endpoint?
        let bridge: Endpoint?
        let bridgeOrigin: String?
        let macDeviceID: String?

        public init(mac: Endpoint?, bridge: Endpoint?, bridgeOrigin: String?, macDeviceID: String?) {
            self.mac = mac
            self.bridge = bridge
            self.bridgeOrigin = bridgeOrigin
            self.macDeviceID = macDeviceID
        }
    }

    public enum Failure: Error, Equatable {
        case unavailable, invalidReceipt, missingNotificationToken
    }

    /// Normalize only an existing saved HTTPS endpoint. The wire must echo
    /// this exact canonical origin, including any nondefault port.
    public static func canonicalBridgeOrigin(_ address: String) -> String? {
        guard let origin = try? HostOrigin(address), origin.url.scheme == "https" else { return nil }
        return origin.url.absoluteString
    }

    @MainActor
    public static func read(_ hosts: Hosts, isCurrent: () -> Bool) async throws -> Status {
        try ensureCurrent(isCurrent)
        async let mac = observe(hosts.mac, change: nil)
        async let bridge = observe(hosts.bridge, change: nil)
        let (macReply, bridgeReply) = await (mac, bridge)
        try ensureCurrent(isCurrent)
        return status(mac: macReply, bridge: bridgeReply, hosts: hosts)
    }

    @MainActor
    public static func enable(
        _ hosts: Hosts, registerTokens: () async throws -> TokenKind, isCurrent: () -> Bool
    ) async throws -> Status {
        try ensureCurrent(isCurrent)
        guard let mac = hosts.mac, let bridge = hosts.bridge, let origin = hosts.bridgeOrigin,
              canonicalBridgeOrigin(origin) == origin, hosts.macDeviceID != nil else { throw Failure.unavailable }

        // Check compatibility on both hosts before enabling either of them.
        async let macState = mac(nil)
        async let bridgeState = bridge(nil)
        let (beforeMac, beforeBridge) = try await (macState, bridgeState)
        try ensureCurrent(isCurrent)
        guard beforeMac.confirmsDisabled || macIdentity(beforeMac, hosts: hosts) != nil,
              beforeBridge.confirmsDisabled || bridgeIdentity(beforeBridge) != nil else { throw Failure.invalidReceipt }

        let tokenKind = try await registerTokens()
        try ensureCurrent(isCurrent)
        let pending = try await mac(.enableMac(bridgeOrigin: origin, tokenKind: tokenKind))
        try ensureCurrent(isCurrent)
        guard let identity = macIdentity(pending, hosts: hosts, allowingProof: true),
              let proof = pending.deviceProof, isHash(proof) else { throw Failure.invalidReceipt }

        let linked = try await bridge(.enableBridge(macDeviceID: identity.macDeviceID, grantHash: identity.grantHash, deviceProof: proof))
        try ensureCurrent(isCurrent)
        guard bridgeIdentity(linked) == identity else { throw Failure.invalidReceipt }
        async let currentMac = mac(nil)
        async let currentBridge = bridge(nil)
        let (afterMac, afterBridge) = try await (currentMac, currentBridge)
        try ensureCurrent(isCurrent)
        guard macIdentity(afterMac, hosts: hosts) == identity,
              bridgeIdentity(afterBridge) == identity else { throw Failure.invalidReceipt }
        return .enabled
    }

    @MainActor
    public static func disable(_ hosts: Hosts, isCurrent: () -> Bool) async throws -> Status {
        try ensureCurrent(isCurrent)
        async let mac = observe(hosts.mac, change: .disable)
        async let bridge = observe(hosts.bridge, change: .disable)
        let (macReply, bridgeReply) = await (mac, bridge)
        try ensureCurrent(isCurrent)
        if macReply?.confirmsDisabled == true, bridgeReply?.confirmsDisabled == true { return .disabled }
        return macReply == nil && bridgeReply == nil ? .unavailable : .incomplete
    }

    private static func observe(_ endpoint: Endpoint?, change: Change?) async -> Reply? {
        guard let endpoint, !Task.isCancelled else { return nil }
        return try? await endpoint(change)
    }

    @MainActor private static func ensureCurrent(_ isCurrent: () -> Bool) throws {
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
    }

    private static func status(mac: Reply?, bridge: Reply?, hosts: Hosts) -> Status {
        if mac?.confirmsDisabled == true, bridge?.confirmsDisabled == true { return .disabled }
        if let mac, let bridge, let identity = macIdentity(mac, hosts: hosts), bridgeIdentity(bridge) == identity { return .enabled }
        return mac == nil && bridge == nil ? .unavailable : .incomplete
    }

    private static func macIdentity(_ reply: Reply, hosts: Hosts, allowingProof: Bool = false) -> Identity? {
        guard let identity = reply.identity, let expectedOrigin = hosts.bridgeOrigin,
              canonicalBridgeOrigin(expectedOrigin) == expectedOrigin,
              reply.bridgeOrigin?.utf8.elementsEqual(expectedOrigin.utf8) == true,
              hosts.macDeviceID?.utf8.elementsEqual(identity.macDeviceID.utf8) == true,
              allowingProof || reply.deviceProof == nil else { return nil }
        return identity
    }

    private static func bridgeIdentity(_ reply: Reply) -> Identity? {
        guard reply.bridgeOrigin == nil, reply.deviceProof == nil else { return nil }
        return reply.identity
    }

    private static func isHash(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
