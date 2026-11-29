import Foundation

/// Which host the Mac chat window shows, and how it reaches it (BF-2721).
///
/// The window shows one host at a time.  This Mac is the loopback harness, or
/// the native engine once that harness is gone (BF-2705).  A server is reached
/// through the owner gate in front of it, with the credential the owner
/// enrolled when the server was tested.  That is the same harness API the
/// window uses on This Mac, so listing bots, reading a thread, sending a turn
/// and adding a bot work on a server as they do here.
///
/// A server bot never runs on this Mac because of this route: a message typed
/// while a server is shown goes to that server, or nowhere if it cannot be
/// reached.  It is never handed to the native engine.
public enum MacWindowRoute: Equatable, Sendable {
    case thisMac
    case server(id: String, name: String)

    public var isServer: Bool {
        if case .server = self { return true }
        return false
    }

    /// The route for a saved record.
    public static func route(for record: HostRecord) -> MacWindowRoute {
        record.isLocal ? .thisMac : .server(id: record.id, name: record.name)
    }

    /// Whether this route shows `record`.
    public func shows(_ record: HostRecord) -> Bool {
        switch self {
        case .thisMac: return record.isLocal
        case .server(let id, _): return record.id == id
        }
    }

    /// What the status pill names once connected.  A server is named, since
    /// its address is long and says nothing; This Mac keeps the label its own
    /// connection already used.
    public func endpointLabel(thisMacLabel: String) -> String {
        switch self {
        case .thisMac: return thisMacLabel
        case .server(_, let name): return name
        }
    }

    /// The record the window opens on at launch; nil means This Mac.
    ///
    /// Under an applied `serverFirst` placement that names a tested server,
    /// that server.  The saved selection alone is not followed: it is what was
    /// asked for, and `applied` is what the controller confirmed.  An untested
    /// server has no saved credential to connect with, so it is not chosen.
    public static func launchRecord(hosts: [HostRecord], placement: PlacementSettings) -> HostRecord? {
        let applied = placement.applied
        guard applied.mode == .serverFirst, let serverID = applied.serverID else { return nil }
        return hosts.first { $0.id == serverID && !$0.isLocal && $0.hostId != nil }
    }

    /// The servers a menu can switch the window to:  the tested ones, in name
    /// order.  An untested server has no saved credential to show it with, so
    /// Settings › Servers stays where a server is tested.  Names that differ
    /// only by case keep their id order, so the list is the same on every Mac.
    public static func switchableServers(in hosts: [HostRecord]) -> [HostRecord] {
        hosts
            .filter { !$0.isLocal && $0.hostId != nil }
            .sorted { lhs, rhs in
                let left = lhs.name.lowercased(), right = rhs.name.lowercased()
                return left != right ? left < right : lhs.id < rhs.id
            }
    }

    /// A server's name for the menu.  Names are not unique, so when another
    /// listed server shares one, the entry also names its address:  two
    /// entries that read the same would move the window to different hosts.
    public static func menuLabel(_ host: HostRecord, in hosts: [HostRecord]) -> String {
        let sharesName = switchableServers(in: hosts).contains {
            $0.id != host.id && $0.name.lowercased() == host.name.lowercased()
        }
        return sharesName ? "\(host.name) (\(host.origin.url.absoluteString))" : host.name
    }
}

/// What one window connection does, decided by the host it shows.
///
/// The reads that follow a hydrated roster (the lifecycle settings, the
/// startup policy and the control status) always address the harness on This
/// Mac, whichever host the window shows, so they stay on every route and are
/// never what a route changes.  A route changes two things: whether the event
/// stream is asked for screen frames, and whether a failure ends the
/// connection instead of being retried.
public struct MacWindowConnectionPlan: Equatable, Sendable {
    public let route: MacWindowRoute
    public init(route: MacWindowRoute) { self.route = route }

    /// Whether the event stream is asked for screen frames.  Screen frames
    /// are This Mac's screen; a server has none to send.
    public var wantsScreenFrames: Bool { route == .thisMac }

    /// The sentence that ends the connection for `error`, or nil when the
    /// connection should retry.  This Mac retries everything, as it always
    /// has.  A server stops when the gate refused its saved credential or the
    /// record cannot be dialed: neither changes by being asked again.  A
    /// network failure still retries, with the same backoff as This Mac.
    public func terminalFailure(after error: Error) -> String? {
        guard route.isServer, MacServerWindowPolicy.endsConnection(after: error) else { return nil }
        if error is SavedHostError { return MacServerWindowPolicy.addressInvalid }
        return MacServerWindowPolicy.credentialRefused(name: route.endpointLabel(thisMacLabel: ""))
    }
}

/// What a window showing a server does differently from one on This Mac.
public enum MacServerWindowPolicy {
    /// Whether a failure is one asking again cannot change.
    public static func endsConnection(after error: Error) -> Bool {
        if let api = error as? APIError {
            guard case let .status(code, _) = api else { return false }
            return code == 401 || code == 403
        }
        return error is SavedHostError
    }

    /// The sentence when a server is shown before it was ever tested.
    public static let credentialMissing =
        "Show this server after testing it: the window connects with the token saved for it."
    /// The sentence when the saved address no longer parses into a route.
    public static let addressInvalid =
        "This server's saved address is not valid.\u{00A0} Remove it and add it again."
    /// The sentence when the gate refused the saved token.
    public static func credentialRefused(name: String) -> String {
        "\(name) refused this Mac's saved token.\u{00A0} Test the server in Settings, then show it in the window again."
    }
}
