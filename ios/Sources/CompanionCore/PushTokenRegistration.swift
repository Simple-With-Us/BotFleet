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

/// Keep only the current device token in memory. A live connection reasserts
/// it even if the previous registry acknowledged it or the app was unpaired
/// when ActivityKit delivered it. Activity-specific update tokens never enter
/// this queue.
@MainActor
public final class PushToStartRegistration {
    private var latest: String?
    /// Also register with an explicitly linked relay, even while the Mac owns the stream.
    public var latestToken: String? { latest }
    private var pending = false
    private var posting = false

    public init() {}

    /// Resolve the live pairing inside each attempt, including a reconnect
    /// queued while an older host was still answering. Only the authenticated
    /// stream owns connection status. A failed POST can retry on reconnect.
    public func synchronize(token: String? = nil, postToLivePairing: (String) async throws -> Void) async {
        if let token {
            guard !token.isEmpty, token != latest else { return }
            latest = token
        }
        pending = true
        guard !posting else { return }
        posting = true
        defer { posting = false }
        while pending, let latest {
            pending = false
            do { try await postToLivePairing(latest) }
            catch { continue }
        }
    }
}
