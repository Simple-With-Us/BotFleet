// TV-Face one-file avatar for BotFleetMac.
//
// Uses the shared AnimatedWebPAvatar + CompanionCore pack registry.  Multi-GIF
// FleetLink packs stay on the phone; the Mac path is one-file only so we never
// pull 480×480 GIF trees into the desktop sidebar.  Pack load failures fall
// through to the SF Symbol mascot so the sidebar never shows an empty face.
//
// Failures are tracked per resolved URL (not one view-wide latch).  Candidate
// order is state-across-hosts then idle/default (see TVFaceOneFilePacks).

import SwiftUI
import CompanionCore

struct MacTVFaceAvatar: View {
    let color: String
    var state: String = "idle"
    var size: CGFloat = 28
    var animated: Bool = true
    var fallbackSymbol: String = "tv"
    var companionBase: URL? = nil

    @State private var failedURLs: Set<String> = []

    private var hostChain: [TVFaceOneFilePacks.AssetHost] {
        var hosts: [TVFaceOneFilePacks.AssetHost] = []
        if let base = companionBase {
            hosts.append(.companion(base: base))
        }
        hosts.append(.githubRaw)
        return hosts
    }

    private var candidateURLs: [URL] {
        TVFaceOneFilePacks.candidateURLs(color: color, state: state, hosts: hostChain)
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
                .id(url.absoluteString)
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
