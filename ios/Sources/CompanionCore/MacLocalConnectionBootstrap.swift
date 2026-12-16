import Foundation

/// Startup must finish reading saved hosts before selecting the route the
/// window shows: This Mac, or a server the applied placement names (BF-2721).
@MainActor
public enum MacLocalConnectionBootstrap {
    /// Connect or present the selected host's failure after its saved records load.
    public static func run(
        loadHosts: () async -> [HostRecord]?,
        isCurrent: () -> Bool,
        select: ([HostRecord]) -> MacWindowConnectionTarget? = { MacWindowRoute.thisMac.connectionTarget(in: $0) },
        open: (MacWindowConnectionTarget) -> Void
    ) async {
        guard isCurrent(), !Task.isCancelled else { return }
        guard let hosts = await loadHosts(), isCurrent(), !Task.isCancelled,
              let target = select(hosts) else { return }
        open(target)
    }
}
