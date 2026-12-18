import Foundation

/// Shared container used to hand pairing state from the legacy
/// `app.botfleet` install to the renamed `app.botfleet.ios` install.
///
/// Both apps must entitle `group.app.botfleet`. `exportLegacyPairingToSharedStorage`
/// copies a private-container blob into this suite at launch so a separately
/// installed `app.botfleet.ios` can import it. The renamed app also reads
/// the suite first, then `UserDefaults.standard` for same-container upgrades.
public enum CompanionAppGroup {
    public static let suiteName = "group.app.botfleet"

    /// Keychain access group matching `$(AppIdentifierPrefix)group.app.botfleet`
    /// in the iOS entitlements (team `CC8UTF7ATG`).
    public static let keychainAccessGroup = "CC8UTF7ATG.group.app.botfleet"
}

/// Where the restorable companion connection blob lives, and how a renamed
/// install reads it without losing a same-container upgrade path.
public enum CompanionConnectionStore {
    public static let connectionKey = "companion.connection"

    /// Suite first (cross-bundle import), then `UserDefaults.standard`
    /// (same-container dual-compat). Returns which store held the data so
    /// callers can promote a standard-only value into the shared suite.
    public static func loadConnectionData(
        shared: UserDefaults? = UserDefaults(suiteName: CompanionAppGroup.suiteName),
        standard: UserDefaults = .standard
    ) -> (data: Data, source: Source)? {
        if let data = shared?.data(forKey: connectionKey), !data.isEmpty {
            return (data, .shared)
        }
        if let data = standard.data(forKey: connectionKey), !data.isEmpty {
            return (data, .standard)
        }
        return nil
    }

    /// Always write the shared suite when available so a future sibling
    /// install can import; also mirror into standard for same-container
    /// relaunches that never see the suite.
    public static func saveConnectionData(
        _ data: Data?,
        shared: UserDefaults? = UserDefaults(suiteName: CompanionAppGroup.suiteName),
        standard: UserDefaults = .standard
    ) {
        if let data {
            shared?.set(data, forKey: connectionKey)
            standard.set(data, forKey: connectionKey)
        } else {
            shared?.removeObject(forKey: connectionKey)
            standard.removeObject(forKey: connectionKey)
        }
    }

    /// After a successful standard-only restore, copy into the suite so the
    /// next launch (or a sibling install that gains export) sees one source.
    public static func promoteStandardToSharedIfNeeded(
        source: Source,
        data: Data,
        shared: UserDefaults? = UserDefaults(suiteName: CompanionAppGroup.suiteName)
    ) {
        guard source == .standard else { return }
        shared?.set(data, forKey: connectionKey)
    }

    /// Legacy-app export: copy a private-container pairing blob into the
    /// app group so a separately installed `app.botfleet.ios` can import it.
    /// Idempotent — does not overwrite a suite that already has data.
    @discardableResult
    public static func exportLegacyPairingToSharedStorage(
        shared: UserDefaults? = UserDefaults(suiteName: CompanionAppGroup.suiteName),
        standard: UserDefaults = .standard
    ) -> Bool {
        if let existing = shared?.data(forKey: connectionKey), !existing.isEmpty {
            return false
        }
        guard let data = standard.data(forKey: connectionKey), !data.isEmpty else {
            return false
        }
        shared?.set(data, forKey: connectionKey)
        return shared?.data(forKey: connectionKey) == data
    }

    public enum Source: Equatable, Sendable {
        case shared
        case standard
    }
}

/// Local observation times. The persisted fields are locally generated
/// pairing or credential-account identifiers and dates.
public struct HostContactHistory {
    private static let key = "host.lastAuthenticatedContact"
    private let defaults: UserDefaults?
    private var dates: [String: Date]

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        dates = defaults?.dictionary(forKey: Self.key) as? [String: Date] ?? [:]
    }

    public func lastReached(_ pairingID: String) -> Date? { dates[pairingID] }

    /// Call after verifying that the response belongs to the current pairing.
    public func recordingResponse(from pairingID: String, at date: Date = Date(),
                                  minimumInterval: TimeInterval = 0) -> Self? {
        guard UUID(uuidString: pairingID) != nil else { return nil }
        if let previous = dates[pairingID], date <= previous.addingTimeInterval(minimumInterval) { return nil }
        var updated = self
        updated.dates[pairingID] = date
        updated.persist()
        return updated
    }

    public func forgetting(_ pairingID: String) -> Self {
        guard dates[pairingID] != nil else { return self }
        var updated = self
        updated.dates.removeValue(forKey: pairingID)
        updated.persist()
        return updated
    }

    public func retaining(_ pairingIDs: Set<String>) -> Self {
        var updated = self
        updated.dates = dates.filter { pairingIDs.contains($0.key) }
        if updated.dates != dates { updated.persist() }
        return updated
    }

    private func persist() {
        if dates.isEmpty { defaults?.removeObject(forKey: Self.key) }
        else { defaults?.set(dates, forKey: Self.key) }
    }
}

/// Custom URL schemes the companion registers. The renamed iOS app owns
/// `botfleet-ios` so it is not racing the legacy `app.botfleet` install for
/// `botfleet://` delivery; legacy stays registered as a fallback so older
/// QR codes and Live Activity taps still open when iOS routes them here.
public enum CompanionURLScheme {
    public static let primary = "botfleet-ios"
    public static let legacy = "botfleet"

    public static let all: [String] = [primary, legacy]

    public static func accepts(_ scheme: String?) -> Bool {
        guard let scheme else { return false }
        let lowered = scheme.lowercased()
        return lowered == primary || lowered == legacy
    }
}
