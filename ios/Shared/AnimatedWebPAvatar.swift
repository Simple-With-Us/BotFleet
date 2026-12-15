// One-file animated WebP host for TV-Face packs (iOS + macOS).
//
// Decodes frames with ImageIO, reads the embedded AVAT manifest via
// CompanionCore, and steps enter / hold / return the same way the web
// AnimatedFileAvatar does.  No UIKit — BotFleetMac can share this view.

import SwiftUI
import ImageIO
import CompanionCore
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif

/// Plays a one-file pack from bytes already on device.
@MainActor
public final class OneFileAvatarPlayer: ObservableObject {
    @Published public private(set) var currentImage: AvatarPlatformImage?
    @Published public private(set) var failed = false
    @Published public private(set) var hasManifest = false

    private var bytes: Data?
    private var manifest: AvatarManifest?
    private var source: CGImageSource?
    private var frameCount = 0
    private var delayMs = 83
    private var task: Task<Void, Never>?
    private var previousState: String?
    /// Decoded frames are shared by every player instance and bounded by
    /// total cost: a fleet list can hold dozens of avatars, and per-instance
    /// caches each retained the full pack's frames.  Keys carry the pack
    /// bytes' SHA-256 digest so two packs never alias a frame index.
    private static let frameCache: NSCache<NSString, AvatarPlatformImage> = {
        let cache = NSCache<NSString, AvatarPlatformImage>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private var packKey = ""

    public init() {}

    public func load(data: Data) {
        task?.cancel()
        bytes = data
        packKey = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        failed = false
        currentImage = nil
        manifest = AvatarWebP.extractManifest(from: data)
        hasManifest = manifest != nil
        let src = CGImageSourceCreateWithData(data as CFData, nil)
        source = src
        frameCount = src.map { CGImageSourceGetCount($0) } ?? 0
        if frameCount == 0 {
            failed = true
            return
        }
        if let m = manifest {
            delayMs = max(1, m.frame.delayMs)
        } else {
            delayMs = 83
        }
        // Resting still until setState
        showFrame(manifest?.restingFrame ?? 0)
    }

    public func setState(_ state: String, animated: Bool) {
        task?.cancel()
        guard let manifest, let source, frameCount > 0 else {
            // Plain image: show first frame only.
            showFrame(0)
            previousState = state
            return
        }
        if !animated {
            let steps = AvatarManifestCodec.planSteps(
                manifest: manifest,
                fromState: nil,
                toState: state
            )
            if let hold = steps.last {
                showFrame(hold.range.from)
            }
            previousState = state
            return
        }
        let from = previousState
        previousState = state
        let steps = AvatarManifestCodec.planSteps(
            manifest: manifest,
            fromState: from,
            toState: state
        )
        task = Task { [weak self] in
            guard let self else { return }
            for step in steps {
                if Task.isCancelled { return }
                await self.play(step: step)
            }
        }
    }

    private func play(step: AvatarStep) async {
        let from = step.range.from
        let to = step.range.to
        let count = max(1, to - from + 1)
        if step.mode == .once {
            for i in 0..<count {
                if Task.isCancelled { return }
                showFrame(from + i)
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            return
        }
        // Loop hold until cancelled by a new setState
        while !Task.isCancelled {
            for i in 0..<count {
                if Task.isCancelled { return }
                showFrame(from + i)
                try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
            }
            if count <= 1 { return } // settled single frame
        }
    }

    private func showFrame(_ index: Int) {
        let idx = max(0, min(index, frameCount - 1))
        let key = "\(packKey)#\(idx)" as NSString
        if let cached = Self.frameCache.object(forKey: key) {
            currentImage = cached
            return
        }
        guard let source else { return }
        guard let cg = CGImageSourceCreateImageAtIndex(source, idx, nil) else { return }
        let image = platformImage(from: cg)
        Self.frameCache.setObject(image, forKey: key, cost: cg.width * cg.height * 4)
        currentImage = image
    }
}

#if canImport(UIKit)
public typealias AvatarPlatformImage = UIImage
#elseif canImport(AppKit)
public typealias AvatarPlatformImage = NSImage
#endif

private func platformImage(from cg: CGImage) -> AvatarPlatformImage {
    #if canImport(UIKit)
    return UIImage(cgImage: cg, scale: 1, orientation: .up)
    #elseif canImport(AppKit)
    return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    #endif
}

/// SwiftUI view that loads a pack URL and plays state changes.
public struct AnimatedWebPAvatar: View {
    let url: URL
    let state: String
    let size: CGFloat
    var animated: Bool = true
    /// Called with the URL that actually failed to load or decode, so the
    /// host view can fall back (TVFaceAvatar switches to its multi-GIF
    /// player) and blacklist that exact URL — never the URL of a later
    /// render, and never for a cancelled load.
    var onFailure: ((URL) -> Void)? = nil

    @StateObject private var player = OneFileAvatarPlayer()
    @State private var loadFailed = false

    public init(url: URL, state: String, size: CGFloat, animated: Bool = true, onFailure: ((URL) -> Void)? = nil) {
        self.url = url
        self.state = state
        self.size = size
        self.animated = animated
        self.onFailure = onFailure
    }

    public var body: some View {
        Group {
            if loadFailed || player.failed {
                Color.clear
            } else if let image = player.currentImage {
                #if canImport(UIKit)
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                #else
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                #endif
            } else {
                ProgressView()
            }
        }
        .frame(width: size, height: size)
        .task(id: url.absoluteString) {
            loadFailed = false
            do {
                let data: Data
                if url.isFileURL {
                    data = try Data(contentsOf: url)
                } else {
                    var request = URLRequest(url: url)
                    request.timeoutInterval = 20
                    request.setValue("BotFleet-Native-TVFace/1.0", forHTTPHeaderField: "User-Agent")
                    let (bytes, response) = try await URLSession.shared.data(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        loadFailed = true
                        onFailure?(url)
                        return
                    }
                    data = bytes
                }
                guard !Task.isCancelled else { return }
                player.load(data: data)
                player.setState(state, animated: animated)
            } catch {
                // A URL change cancels this task mid-flight; the throw is
                // not a failure of either URL and must not blacklist the
                // replacement the view moved on to.
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
                loadFailed = true
                onFailure?(url)
            }
        }
        .onChange(of: state) { _, new in
            player.setState(new, animated: animated)
        }
        .onChange(of: player.failed) { _, failed in
            if failed { onFailure?(url) }
        }
        .onChange(of: animated) { _, new in
            player.setState(state, animated: new)
        }
    }
}
