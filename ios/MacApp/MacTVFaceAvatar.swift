// TV-Face one-file avatar for BotFleetMac.
//
// Uses the shared AnimatedWebPAvatar + CompanionCore pack registry.  Multi-GIF
// FleetLink packs stay on the phone; the Mac path is one-file only so we never
// pull 480×480 GIF trees into the desktop sidebar.  Pack load failures fall
// through to the SF Symbol mascot so the sidebar never shows an empty face.
//
// Failures are tracked per resolved URL (not one view-wide latch), so a 404 on
// idle does not suppress a different busy pack, and companion failure can still
// fall through to GitHub raw.

import SwiftUI
import CompanionCore

struct MacTVFaceAvatar: View {
    let color: String
    var state: String = "idle"
    var size: CGFloat = 28
    var animated: Bool = true
    /// Symbol used when every candidate pack URL fails.
    var fallbackSymbol: String = "tv"
    /// Paired harness base when available; otherwise GitHub raw only.
    var companionBase: URL? = nil

    /// Absolute-string keys of pack URLs that already 404'd or failed to decode.
    @State private var failedURLs: Set<String> = []

    private var hostChain: [TVFaceOneFilePacks.AssetHost] {
        var hosts: [TVFaceOneFilePacks.AssetHost] = []
        if let base = companionBase {
            hosts.append(.companion(base: base))
        }
        hosts.append(.githubRaw)
        return hosts
    }

    /// Prefer the requested state on every host before dropping to the idle
    /// shell, so a companion 404 on the requested state cannot hide the same
    /// pack on GitHub raw behind companion idle/default art.  The default
    /// pack (orange shell art) is the last resort on each host.
    private var candidateURLs: [URL] {
        var out: [URL] = []
        var seen = Set<String>()
        func append(_ url: URL) {
            let id = url.absoluteString
            guard !seen.contains(id) else { return }
            seen.insert(id)
            out.append(url)
        }
        let stateKeys = [state, "idle"]
        for key in stateKeys {
            for host in hostChain {
                if let url = TVFaceOneFilePacks.packURL(color: color, state: key, host: host) {
                    append(url)
                }
            }
        }
        for host in hostChain {
            append(host.url(forBasename: "tvface-default.webp"))
        }
        return out
    }

    private var packURL: URL? {
        candidateURLs.first { !failedURLs.contains($0.absoluteString) }
    }

    var body: some View {
        Group {
            if let url = packURL {
                AnimatedWebPAvatar(
                    url: url,
                    state: state,
                    size: size,
                    animated: animated,
                    onFailure: { failedURL in
                        failedURLs.insert(failedURL.absoluteString)
                    }
                )
            } else {
                symbolFallback
            }
        }
        .frame(width: size, height: size)
        .onChange(of: color) { _, _ in failedURLs = [] }
        .onChange(of: companionBase?.absoluteString) { _, _ in failedURLs = [] }
        .accessibilityHidden(true)
    }

    private var symbolFallback: some View {
        Image(systemName: fallbackSymbol)
            .resizable()
            .scaledToFit()
            .frame(width: max(12, size - 4), height: max(12, size - 4))
            .foregroundColor(.accentColor)
            .padding(4)
            .frame(width: size, height: size)
            .background(Color.accentColor.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}
