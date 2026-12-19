// TV-Face one-file avatar for BotFleetMac.
//
// Uses the shared AnimatedWebPAvatar + CompanionCore pack registry.  Multi-GIF
// trees stay on the phone.  A state with no one-file pack (git, fleet, webhook,
// routine, screen) shows that situation's PNG still first, then the idle pack,
// then the SF Symbol, so the sidebar never downloads a 480×480 GIF tree and
// never shows an empty face.
//
// Failures are tracked per resolved URL (not one view-wide latch).  Candidate
// order is state-across-hosts then idle/default (see TVFaceOneFilePacks).

import SwiftUI
import AppKit
import ImageIO
import CompanionCore

struct MacTVFaceAvatar: View {
    let color: String
    var state: String = "idle"
    var size: CGFloat = 28
    var animated: Bool = true
    var fallbackSymbol: String = "tv"
    var companionBase: URL? = nil

    @State private var failedURLs: Set<String> = []
    @State private var stillFailed = false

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

    /// Situation still for the five states that have no one-file pack.
    /// Cleared after a failed load so the idle pack can take over.
    private var situationStill: URL? {
        guard !stillFailed else { return nil }
        return TVFaceOneFilePacks.situationStillURL(color: color, state: state)
    }

    var body: some View {
        Group {
            if let still = situationStill {
                SituationStillView(url: still, size: size) {
                    stillFailed = true
                }
                .id(still.absoluteString)
            } else if let url = packURL {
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
        .onChange(of: color) { _, _ in resetFallbacks() }
        .onChange(of: state) { _, _ in resetFallbacks() }
        .onChange(of: companionBase?.absoluteString) { _, _ in resetFallbacks() }
        .accessibilityHidden(true)
    }

    private func resetFallbacks() {
        failedURLs = []
        stillFailed = false
    }

    /// One situation PNG, decoded to the sidebar size. A failed load hands
    /// the face back to the idle one-file pack.
    private struct SituationStillView: View {
        let url: URL
        let size: CGFloat
        let onFailure: () -> Void
        @State private var image: NSImage?

        private static let stillCache: NSCache<NSURL, NSImage> = {
            let cache = NSCache<NSURL, NSImage>()
            cache.totalCostLimit = 16 * 1024 * 1024
            return cache
        }()

        var body: some View {
            Group {
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .interpolation(.medium)
                        .scaledToFit()
                } else {
                    ProgressView()
                }
            }
            .task(id: url.absoluteString) {
                await load()
            }
        }

        private func load() async {
            if let cached = Self.stillCache.object(forKey: url as NSURL) {
                image = cached
                return
            }
            image = nil
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            request.setValue("BotFleetMac-TVFace/1.0", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await OneFileAvatarPlayer.packSession.data(for: request)
                if Task.isCancelled { return }
                guard let http = response as? HTTPURLResponse,
                      (200..<300).contains(http.statusCode),
                      let thumb = Self.thumbnail(data: data, maxPixel: max(16, Int(size * 3)))
                else {
                    onFailure()
                    return
                }
                let cost = max(1, Int(thumb.size.width * thumb.size.height * 4))
                Self.stillCache.setObject(thumb, forKey: url as NSURL, cost: cost)
                image = thumb
            } catch {
                if Task.isCancelled { return }
                onFailure()
            }
        }

        private static func thumbnail(data: Data, maxPixel: Int) -> NSImage? {
            let opts = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let src = CGImageSourceCreateWithData(data as CFData, opts) else { return nil }
            let thumbOpts = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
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
