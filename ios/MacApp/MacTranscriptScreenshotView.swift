import AppKit
import CompanionCore
import SwiftUI
import UniformTypeIdentifiers

struct MacTranscriptScreenshotView: View {
    var message: Message
    let target: MacSession.ComposerTarget
    let onPreview: () -> Void
    @EnvironmentObject private var session: MacSession
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            DisclosureGroup(isExpanded: $isExpanded) {
                if isExpanded {
                    if session.composerTarget == target, session.status.isConnected {
                        ScreenshotDetail(message: message, target: target, isExpanded: $isExpanded, onPreview: onPreview)
                            .id(target)
                    } else {
                        Text("Screenshot Unavailable").foregroundStyle(.secondary)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Label("Screenshot Captured", systemImage: "photo")
                    if let sender = message.from?.name {
                        Text(verbatim: sender).foregroundStyle(.secondary)
                    }
                }
                .font(.callout.weight(.medium))
            }
            .disclosureGroupStyle(MacTranscriptDisclosureStyle(
                expandHelp: "Show the captured screenshot",
                collapseHelp: "Hide the captured screenshot"
            ))
            if let caption = message.text, !caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                MarkdownText(renderedBlocks: session.transcriptEngine.renderedBlocks(for: message))
                    .font(.callout)
                    .textSelection(.enabled)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
        .padding(.leading, 35)
    }
}

private struct ScreenshotDetail: View {
    var message: Message
    var target: MacSession.ComposerTarget
    @Binding var isExpanded: Bool
    let onPreview: () -> Void
    @EnvironmentObject private var session: MacSession
    @State private var phase = Phase.loading
    @State private var attempt = 0
    @State private var copyFailed = false

    private enum Phase {
        case loading, unavailable, failed
        case ready(ScreenshotPixels)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch phase {
            case .ready(let pixels):
                Button(action: onPreview) {
                    Image(pixels.thumbnail, scale: 1, label: Text("Captured screenshot"))
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 380)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Screenshot Preview")
                Button("Copy Image", systemImage: "doc.on.doc") {
                    guard isExpanded, session.composerTarget == target else { return }
                    let pasteboard = NSPasteboard.general
                    pasteboard.prepareForNewContents(with: .currentHostOnly)
                    copyFailed = !pasteboard.setData(pixels.data, forType: .init(pixels.type.identifier))
                }
                .help("Copy the original image to the clipboard")
                if copyFailed {
                    Text("Couldn’t copy the screenshot.").foregroundStyle(.secondary)
                }
            case .loading:
                ProgressView("Loading Screenshot…").controlSize(.small)
            case .unavailable:
                Text("Screenshot Unavailable").foregroundStyle(.secondary)
            case .failed:
                Text("Couldn’t load the screenshot.").foregroundStyle(.secondary)
                Button("Retry") { attempt += 1 }
                    .help("Load the captured screenshot again")
            }
        }
        .font(.callout)
        .padding(.top, 4)
        .task(id: attempt) { await load() }
        .onDisappear {
            phase = .loading
            copyFailed = false
        }
    }

    private var isCurrent: Bool {
        isExpanded && !Task.isCancelled && session.composerTarget == target && session.status.isConnected
    }

    private func load() async {
        guard isCurrent else { return }
        phase = .loading
        if let inline = message.png, let pixels = await ScreenshotPixels.decode({ Data(base64Encoded: inline) }) {
            guard isCurrent else { return }
            phase = .ready(pixels)
            return
        }
        guard isCurrent else { return }
        guard message.hasImage == true else {
            phase = .unavailable
            return
        }
        do {
            let data = try await session.historicalTranscriptImage(messageID: message.id, for: target)
            guard isCurrent else { return }
            let pixels = await ScreenshotPixels.decode { data }
            guard isCurrent else { return }
            phase = pixels.map(Phase.ready) ?? .unavailable
        } catch {
            guard isCurrent else { return }
            phase = .failed
        }
    }
}

private struct ScreenshotPixels: Sendable {
    var thumbnail: CGImage
    var data: Data
    var type: UTType

    // Keep both the base64 conversion and the bounded ImageIO decode off the main actor.
    nonisolated static func decode(_ bytes: @Sendable () -> Data?) async -> Self? {
        guard !Task.isCancelled, let data = bytes() else { return nil }
        let type: UTType
        switch ChatAttachments.sniffImageMIME(data) {
        case "image/png": type = .png
        case "image/jpeg": type = .jpeg
        default: return nil
        }
        guard let thumbnail = ComposerPendingThumbnailCache.downsample(data: data, maxPixelSize: 1280),
              !Task.isCancelled else { return nil }
        return Self(thumbnail: thumbnail.cgImage, data: data, type: type)
    }
}
