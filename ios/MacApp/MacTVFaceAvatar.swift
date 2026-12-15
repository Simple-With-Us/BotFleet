// TV-Face one-file avatar for BotFleetMac.
//
// Uses the shared AnimatedWebPAvatar + CompanionCore pack registry.  Multi-GIF
// FleetLink packs stay on the phone; the Mac path is one-file only so we never
// pull 480×480 GIF trees into the desktop sidebar.  Pack load failures fall
// through to the SF Symbol mascot so the sidebar never shows an empty face.

import SwiftUI
import CompanionCore

struct MacTVFaceAvatar: View {
    let color: String
    var state: String = "idle"
    var size: CGFloat = 28
    var animated: Bool = true
    /// Symbol used when the pack URL 404s or decode fails.
    var fallbackSymbol: String = "tv"
    /// Paired harness base when available; otherwise GitHub raw.
    var companionBase: URL? = nil

    @State private var packFailed = false

    private var host: TVFaceOneFilePacks.AssetHost {
        TVFaceOneFilePacks.resolveHost(companionBase: companionBase)
    }

    private var packURL: URL? {
        guard !packFailed else { return nil }
        if let url = TVFaceOneFilePacks.packURL(color: color, state: state, host: host) {
            return url
        }
        // Prefer idle shell of the same color, then default pack.
        if let idle = TVFaceOneFilePacks.packURL(color: color, state: "idle", host: host) {
            return idle
        }
        return TVFaceOneFilePacks.AssetHost.githubRaw.url(forBasename: "tvface-default.webp")
    }

    var body: some View {
        Group {
            if let url = packURL {
                AnimatedWebPAvatar(
                    url: url,
                    state: state,
                    size: size,
                    animated: animated,
                    onFailure: { packFailed = true }
                )
            } else {
                symbolFallback
            }
        }
        .frame(width: size, height: size)
        .onChange(of: color) { _, _ in packFailed = false }
        .onChange(of: companionBase?.absoluteString) { _, _ in packFailed = false }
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
