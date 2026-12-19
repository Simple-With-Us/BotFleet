// Situation-driven bot identity for BotFleetMac.
//
// Supports every BotFleet avatar crop:
// - `.tvface`: one-file WebP pack with situation stills & symbol fallback.
// - `.animated`: uploaded one-file WebP/AVAT pack (with live recoloring),
//   falling back to a static image, then the palette-tinted SF Symbol mascot.
// - `.circle` / `.rounded` / `.square`: cached authenticated image fetch.
// - `.mascot`: lightweight SF Symbol tinted with the bot's palette color.

import SwiftUI
import AppKit
import CompanionCore

enum MacAvatarColor {
    static func color(for name: String) -> Color? {
        guard let hex = MacMascotPalette.colors[name] else { return nil }
        return color(hex: hex)
    }

    static func color(hex: String) -> Color? {
        let trimmed = hex.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        let digits = trimmed.hasPrefix("#") ? String(trimmed.dropFirst()) : trimmed
        guard digits.count == 6, let value = UInt64(digits, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}

struct MacBotAvatar: View {
    let bot: Bot
    let expression: MacMascotExpression
    var size: CGFloat = 28
    var animated: Bool = true
    @EnvironmentObject private var session: MacSession
    @State private var staticImage: NSImage?
    @State private var animatedData: Data?
    @State private var failed = false

    private var crop: AvatarCrop { bot.avatarCrop ?? .mascot }
    private var usesTVFace: Bool { crop == .tvface }
    private var usesAnimatedPack: Bool { crop == .animated && animatedData != nil && !failed }
    private var usesStaticImage: Bool {
        crop != .mascot && crop != .tvface && bot.avatarUrl != nil && !failed && staticImage != nil
    }

    private var companionBase: URL? {
        TVFaceOneFilePacks.companionBase(host: session.host, port: session.port)
    }

    private var mascotTint: Color {
        MacAvatarColor.color(for: bot.color) ?? .accentColor
    }

    private var imageMask: AnyShape {
        switch crop {
        case .circle: return AnyShape(Circle())
        case .rounded: return AnyShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
        case .square, .mascot, .tvface, .animated: return AnyShape(Rectangle())
        }
    }

    /// The coarse expression from the row, upgraded when the visible transcript
    /// has a tool still running.  The chat views keep passing the coarse face,
    /// so this is the only place the Mac avatar learns the tool.
    private var drawnExpression: MacMascotExpression {
        if expression == .sleeping || expression == .poweringDown {
            return expression
        }
        let last = session.state.visibleTranscript(
            forThread: bot.threadId,
            activeLeafId: bot.activeLeafId
        ).last
        if let name = ActivityFace.liveStateName(
            kind: last?.kind.rawValue ?? "",
            toolName: last?.tool?.name,
            ok: last?.tool?.ok
        ), let live = MacMascotExpression(rawValue: name) {
            return live
        }
        return expression
    }

    var body: some View {
        Group {
            if usesTVFace {
                MacTVFaceAvatar(
                    color: bot.color,
                    state: drawnExpression.rawValue,
                    size: size,
                    animated: animated,
                    fallbackSymbol: drawnExpression.symbolName,
                    companionBase: companionBase
                )
            } else if usesAnimatedPack, let animatedData {
                AnimatedWebPAvatar(
                    data: animatedData,
                    state: drawnExpression.rawValue,
                    size: size,
                    animated: animated,
                    recolorColor: bot.color,
                    recolorable: bot.recolorable ?? .none
                )
                .clipShape(imageMask)
            } else if usesStaticImage, let staticImage {
                Image(nsImage: staticImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(imageMask)
            } else {
                Image(systemName: drawnExpression.symbolName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: max(12, size - 4), height: max(12, size - 4))
                    .foregroundColor(mascotTint)
                    .padding(4)
                    .frame(width: size, height: size)
                    .background(mascotTint.opacity(0.14))
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            }
        }
        .frame(width: size, height: size)
        .task(id: "\(bot.avatarUrl ?? "")|\(crop.rawValue)") {
            staticImage = nil
            animatedData = nil
            failed = false
            guard crop != .mascot, crop != .tvface, let path = bot.avatarUrl else { return }
            let data = await session.avatarData(forPath: path)
            guard !Task.isCancelled else { return }
            guard let data else {
                failed = true
                return
            }
            if crop == .animated, AvatarWebP.extractManifest(from: data) != nil {
                animatedData = data
                return
            }
            guard let decoded = Self.cachedImage(for: data) else {
                failed = true
                return
            }
            guard !Task.isCancelled else { return }
            staticImage = decoded
        }
        .help(drawnExpression.displayLabel)
        .accessibilityHidden(true)
    }

    private static let decodedImageCache: NSCache<NSData, NSImage> = {
        let cache = NSCache<NSData, NSImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    private static func cachedImage(for data: Data) -> NSImage? {
        let key = data as NSData
        if let cached = decodedImageCache.object(forKey: key) {
            return cached
        }
        guard let image = NSImage(data: data) else { return nil }
        let approxBytes = max(1, Int(image.size.width * image.size.height) * 4)
        decodedImageCache.setObject(image, forKey: key, cost: approxBytes)
        return image
    }
}
