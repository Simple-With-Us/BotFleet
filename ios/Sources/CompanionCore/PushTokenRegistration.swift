import CryptoKit
import Foundation

/// Successful APNs registrations, keyed by the pairing that owns the device
/// registry. Multiple addresses for a pairing reach the same registry.
public struct PushTokenRegistration: Codable, Sendable {
    private var digestByPairing: [String: Data] = [:]

    public init() {}

    public func shouldPost(_ token: String, pairingID: String) -> Bool {
        digestByPairing[pairingID] != Self.digest(token)
    }

    public mutating func recordSuccess(_ token: String, pairingID: String) {
        digestByPairing[pairingID] = Self.digest(token)
    }

    public mutating func forget(pairingID: String) {
        digestByPairing.removeValue(forKey: pairingID)
    }

    private static func digest(_ token: String) -> Data {
        let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Data(SHA256.hash(data: Data(normalized.utf8)))
    }
}
