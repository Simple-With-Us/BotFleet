// One-file TV-Face pack registry — mirrors src/components/tv-face/packs.ts.
//
// When a color + bot state maps to a shipped pack, native surfaces play that
// WebP through the AVAT player.  Colors / states without a pack keep the
// multi-GIF (iOS) or SF-Symbol (Mac) fallback.

import Foundation

/// Color key for pack lookup (includes default alias).
public typealias TVFacePackSkin = String

public enum TVFaceOneFilePacks {
    /// Basenames under public/tv-face/packs/ that ship.
    public static let shipped: Set<String> = [
        "tvface-default.webp",
        "tvface-thinking.webp",
        "tvface-blue.webp",
        "tvface-green.webp",
        "tvface-purple.webp",
        "tvface-pink.webp",
        "tvface-red.webp",
        "tvface-cyan.webp",
        "tvface-yellow.webp",
        "tvface-teal.webp",
        "tvface-coral.webp",
        "tvface-white.webp",
        "tvface-black.webp",
    ]

    private static let primary: [String: String] = [
        "orange": "tvface-default.webp",
        "default": "tvface-default.webp",
        "blue": "tvface-blue.webp",
        "green": "tvface-green.webp",
        "purple": "tvface-purple.webp",
        "pink": "tvface-pink.webp",
        "red": "tvface-red.webp",
        "cyan": "tvface-cyan.webp",
        "yellow": "tvface-yellow.webp",
        "teal": "tvface-teal.webp",
        "coral": "tvface-coral.webp",
        "white": "tvface-white.webp",
        "black": "tvface-black.webp",
    ]

    private static let thinking: [String: String] = [
        "orange": "tvface-thinking.webp",
        "default": "tvface-thinking.webp",
    ]

    /// States still multi-GIF only (not in expand plan).
    private static let multiGifOnly: Set<String> = [
        "fleet", "routine", "screen", "git", "webhook",
    ]

    /// Relative public path prefix (web + companion host).
    public static let packBasePath = "/tv-face/packs"

    /// Basename for this color + bot state, or nil when multi-GIF / symbol fallback.
    public static func packBasename(color: String, state: String) -> String? {
        let key = color == "default" ? "default" : color
        let isDefaultFamily = key == "orange" || key == "default"

        if state == "thinking" {
            if isDefaultFamily, let name = thinking[key], shipped.contains(name) {
                return name
            }
            // Expanded color shells embed thinking.
            guard let name = primary[key], shipped.contains(name) else { return nil }
            return name
        }

        if multiGifOnly.contains(state) {
            return nil
        }

        guard let name = primary[key], shipped.contains(name) else { return nil }
        return name
    }

    /// PNG still for a state that has no one-file pack.
    ///
    /// Mac shows this before the idle color shell so git, fleet, webhook,
    /// routine and screen keep their own face. The sidebar never downloads
    /// the enter/hold/return GIF tree. Nil for every state that already has
    /// a pack, and for any name outside that five.
    public static func situationStillURL(color: String, state: String) -> URL? {
        guard multiGifOnly.contains(state) else { return nil }
        let skin = stillSkin(color)
        let root: URL
        if skin == "default" {
            root = URL(string: "https://fleetlink.online/TV-Face/botfleet")!
        } else {
            root = URL(string: "https://fleetlink.online/TV-Face/botfleet-skins/\(skin)")!
        }
        return root.appendingPathComponent("stills").appendingPathComponent("\(state).png")
    }

    /// Same skin directory as the iPhone sheet. Orange and unknown colors use
    /// the default pack root.
    private static func stillSkin(_ color: String) -> String {
        let skins: Set<String> = [
            "blue", "green", "purple", "pink", "red",
            "cyan", "yellow", "teal", "coral", "white", "black",
        ]
        if skins.contains(color) { return color }
        return "default"
    }

    /// Absolute URL helpers for CDN / raw / local companion.
    public enum AssetHost: Sendable {
        /// GitHub raw main (dev / fallback).
        case githubRaw
        /// Paired companion or Vite public path on the host.
        case companion(base: URL)
        /// Custom root that already ends at …/packs or the packs parent.
        case custom(URL)

        public func url(forBasename name: String) -> URL {
            switch self {
            case .githubRaw:
                return URL(string:
                    "https://raw.githubusercontent.com/Simple-With-Us/BotFleet/main/public/tv-face/packs/\(name)"
                )!
            case .companion(let base):
                return base
                    .appendingPathComponent("tv-face")
                    .appendingPathComponent("packs")
                    .appendingPathComponent(name)
            case .custom(let root):
                return root.appendingPathComponent(name)
            }
        }
    }

    public static func packURL(color: String, state: String, host: AssetHost) -> URL? {
        guard let name = packBasename(color: color, state: state) else { return nil }
        return host.url(forBasename: name)
    }

    /// Bot state wire name used in AVAT state keys (idle → idle, etc.).
    /// The pack mostly keys on working / speaking / thinking / *; the player
    /// passes the live bot state string so `*` covers the rest.
    public static func packStateKey(botState: String) -> String {
        botState
    }

    /// Prefer the paired companion when it can serve public packs; otherwise
    /// GitHub raw of main.  Callers may still fall back multi-GIF on load fail.
    public static func resolveHost(companionBase: URL?) -> AssetHost {
        guard let base = companionBase else { return .githubRaw }
        return .companion(base: base)
    }

    /// Build a companion base URL from a Connection-style host/port pair.
    public static func companionBase(host: String, port: Int) -> URL? {
        var c = URLComponents()
        c.scheme = (port == 443) ? "https" : "http"
        c.host = host
        if port != 80 && port != 443 {
            c.port = port
        }
        return c.url
    }

    /// Ordered pack URLs: requested state on every host, then idle, then default pack.
    /// State is ranked across hosts before any idle/default so a companion 404 on
    /// the requested state cannot hide the same expression on GitHub raw.

    /// Ordered pack URLs for load fallback.
    ///
    /// - Parameter includeIdleAndDefaultFallback: Mac policy.  When true, after
    ///   the requested state is tried on every host, idle and the orange default
    ///   pack are appended so the sidebar still shows a same-color TV.  When
    ///   false (iOS), only the requested state is tried — if the registry has
    ///   no basename for that state (`fleet` / `git` / …), the result is empty
    ///   and the multi-GIF tree keeps the exact situation (Jet #2440 review).
    public static func candidateURLs(
        color: String,
        state: String,
        hosts: [AssetHost],
        includeIdleAndDefaultFallback: Bool = true
    ) -> [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        func append(_ url: URL) {
            let id = url.absoluteString
            guard !seen.contains(id) else { return }
            seen.insert(id)
            out.append(url)
        }
        // Requested state on every host first.
        for host in hosts {
            if let url = packURL(color: color, state: state, host: host) {
                append(url)
            }
        }
        guard includeIdleAndDefaultFallback else { return out }
        // Mac: idle shell of the same color, then default pack, per host.
        for host in hosts {
            if state != "idle", let url = packURL(color: color, state: "idle", host: host) {
                append(url)
            }
        }
        for host in hosts {
            append(host.url(forBasename: "tvface-default.webp"))
        }
        return out
    }

}
