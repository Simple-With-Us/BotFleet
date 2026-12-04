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
    /// entries stay first, so an explicit location still wins.  Order matches
    /// `knownDirs()` in `server/env-path.ts`, plus nvm version bins.
    public static func supplementalDirectories(home: String?) -> [String] {
        var directories: [String] = []
        if let home = normalizedHome(home) {
            directories.append(contentsOf: [
                "\(home)/.minimax-code/bin",
                "\(home)/.kimi-code/bin",
                "\(home)/.local/bin",
                "\(home)/.npm-global/bin",
                "\(home)/.grok/bin",
                "\(home)/.opencode/bin",
                "\(home)/.claude/local",
                "\(home)/apps/clutch-runtime",
                "\(home)/apps/dsh-runtime",
            ])
        }
        directories.append(contentsOf: [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin",
        ])
        if let home = normalizedHome(home) {
            var userDirs: [String] = [
                "\(home)/.volta/bin",
                "\(home)/.bun/bin",
                "\(home)/.asdf/shims",
                "\(home)/.deno/bin",
                "\(home)/bin",
            ]
            userDirs.append(contentsOf: nvmBinDirectories(home: home))
            directories.append(contentsOf: userDirs)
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
        if let home = normalizedHome(home) {
            parts = promoteCanonicalInstallerDirs(parts: parts, home: home)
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

    /// nvm keeps every node version's bin dir separately; newest semver first.
    static func nvmBinDirectories(home: String) -> [String] {
        let base = "\(home)/.nvm/versions/node"
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: base) else {
            return []
        }
        let versions = names.filter { $0.hasPrefix("v") }
        let sorted = versions.sorted { lhs, rhs in
            lhs.compare(rhs, options: .numeric) == .orderedDescending
        }
        return sorted.map { "\(base)/\($0)/bin" }
    }

    /// Move canonical installer dirs ahead of `~/.local/bin` when the farm
    /// shadows that installer's CLI — same rule as `promoteCanonicalDirs` in
    /// `server/env-path.ts`.
    private static func promoteCanonicalInstallerDirs(parts: [String], home: String) -> [String] {
        let symlinkFarm = "\(home)/.local/bin"
        guard let farmIndex = parts.firstIndex(of: symlinkFarm) else { return parts }
        let canonicals: [(dir: String, shim: String)] = [
            ("\(home)/.minimax-code/bin", "mcode"),
            ("\(home)/.kimi-code/bin", "kimi"),
        ]
        let fm = FileManager.default
        let toHoist = canonicals.filter { entry in
            guard let dirIndex = parts.firstIndex(of: entry.dir), dirIndex > farmIndex else { return false }
            return fm.fileExists(atPath: "\(symlinkFarm)/\(entry.shim)")
                && fm.fileExists(atPath: "\(entry.dir)/\(entry.shim)")
        }.map(\.dir)
        if toHoist.isEmpty { return parts }
        var out: [String] = []
        var seen = Set<String>()
        for part in parts {
            if part == symlinkFarm {
                for dir in toHoist where !seen.contains(dir) {
                    out.append(dir)
                    seen.insert(dir)
                }
            }
            if seen.contains(part) { continue }
            out.append(part)
            seen.insert(part)
        }
        return out
    }

    private static func normalizedHome(_ home: String?) -> String? {
        guard let home else { return nil }
        let trimmed = home.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("\0") else { return nil }
        return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
    }
}
