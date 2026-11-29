import Foundation

/// Startup must finish reading saved hosts before selecting the route the
/// window shows: This Mac, or a server the applied placement names (BF-2721).
@MainActor
public enum MacLocalConnectionBootstrap {
    /// `prefer` names a record to show instead of This Mac, or nil to keep
    /// This Mac.  It is honoured only when that record dials, and only beside
    /// a valid This Mac record, which stays the anchor to fall back to.
    public static func run(
        loadHosts: () async -> [HostRecord]?,
        isCurrent: () -> Bool,
        prefer: (([HostRecord]) -> HostRecord?)? = nil,
        connect: (HostRecord) -> Void
    ) async {
        guard isCurrent(), !Task.isCancelled else { return }
        let hosts = await loadHosts()
        guard isCurrent(), !Task.isCancelled,
              let local = hosts?.first(where: \.isLocal),
              (try? local.companionConnection()) != nil else { return }
        let preferred = prefer?(hosts ?? []).flatMap { record in
            (try? record.companionConnection()) != nil ? record : nil
        }
        // No suspension between eligibility and connecting: a disconnect wins.
        connect(preferred ?? local)
    }
}
