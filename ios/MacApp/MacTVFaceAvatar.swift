// TV-Face one-file avatar for BotFleetMac.
//
// Uses the shared AnimatedWebPAvatar + CompanionCore pack registry.  Multi-GIF
// FleetLink packs stay on the phone; the Mac path is one-file only so we never
// pull 480×480 GIF trees into the desktop sidebar.

import SwiftUI
import CompanionCore

struct MacTVFaceAvatar: View {
    let color: String
    var state: String = "idle"
    var size: CGFloat = 28
    var animated: Bool = true
    /// Paired harness base when available; otherwise GitHub raw.
    var companionBase: URL? = nil

    private var host: TVFaceOneFilePacks.AssetHost {
        TVFaceOneFilePacks.resolveHost(companionBase: companionBase)
    }

    private var packURL: URL? {
        TVFaceOneFilePacks.packURL(color: color, state: state, host: host)
    }

    var body: some View {
        Group {
            if let url = packURL {
                AnimatedWebPAvatar(url: url, state: state, size: size, animated: animated)
            } else if let fallback = TVFaceOneFilePacks.packURL(
                color: color,
                state: "idle",
                host: host
            ) {
                AnimatedWebPAvatar(url: fallback, state: state, size: size, animated: animated)
            } else {
                AnimatedWebPAvatar(
                    url: TVFaceOneFilePacks.AssetHost.githubRaw.url(forBasename: "tvface-default.webp"),
                    state: state,
                    size: size,
                    animated: animated
                )
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
