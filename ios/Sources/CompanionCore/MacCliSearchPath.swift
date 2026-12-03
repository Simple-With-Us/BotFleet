import Foundation

/// Where a Mac app looks for the engine programs it launches.
///
/// An app opened from the Finder inherits a short `PATH`
/// (`/usr/bin:/bin:/usr/sbin:/sbin`).  The same program, run from Terminal
/// as `muse exec`, is found because the shell's `PATH` also contains the
/// user and Homebrew directories the installer used.  Searching only the
/// app's own `PATH` makes that launch fail before any engine protocol
/// starts, and the typed message is the only row left in the store.
public enum MacCliSearchPath {
    /// Directories added after the caller's own `PATH`.  The caller's
    /// entries stay first, so an explicit location still wins.
    public static func supplementalDirectories(home: String?) -> [String] {
        var directories = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ]
        if let home = normalizedHome(home) {
            directories.insert(contentsOf: [
                "\(home)/.local/bin",
                "\(home)/bin",
                "\(home)/.npm-global/bin",
                "\(home)/.volta/bin",
            ], at: 0)
        }
        return directories
    }

    /// `path` followed by the supplemental directories, without duplicates.
    public static func augmented(path: String?, home: String?) -> String {
        var parts: [String] = []
        var seen = Set<String>()
        func append(_ raw: String) {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, seen.insert(value).inserted else { return }
            parts.append(value)
        }
        for part in (path ?? "").split(separator: ":", omittingEmptySubsequences: false) {
            append(String(part))
        }
        for directory in supplementalDirectories(home: home) {
            append(directory)
        }
        return parts.joined(separator: ":")
    }

    /// How a launch may look up a program name.
    public enum Search: Sendable {
        /// Search the caller's path and the usual user and Homebrew directories.
        case widenedPath
        /// The spawn spec removed `PATH`.  Only a full path is accepted.
        case absoluteOnly
    }

    /// The absolute path of `executable`, or nil when none of the searched
    /// directories contains it.  A value that already contains a slash is
    /// used as given, except when search is `.absoluteOnly`: then only a
    /// path that starts with `/` is accepted.
    public static func resolve(
        executable: String,
        path: String?,
        home: String?,
        search: Search = .widenedPath,
        isExecutable: (String) -> Bool
    ) -> String? {
        if search == .absoluteOnly {
            guard executable.hasPrefix("/") else { return nil }
            return isExecutable(executable) ? executable : nil
        }
        if executable.contains("/") {
            return isExecutable(executable) ? executable : nil
        }
        let searchPath = augmented(path: path, home: home)
        for directory in searchPath.split(separator: ":") {
            let candidate = String(directory) + "/" + executable
            if isExecutable(candidate) { return candidate }
        }
        return nil
    }

    private static func normalizedHome(_ home: String?) -> String? {
        guard let home else { return nil }
        let trimmed = home.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    }
}
