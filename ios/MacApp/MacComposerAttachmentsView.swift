// The native Mac app's composer attachments:  the button that picks
// files, the strip that holds them until the message goes out, and the
// picture a sent attachment is drawn as in the transcript.
//
// The rules about what may be attached live in CompanionCore, next to the
// phone's own rules,  so they can be tested without an app or a harness.

import AppKit
import CompanionCore
import SwiftUI
import UniformTypeIdentifiers

/// The files a drop or a paste brought in.
enum MacAttachmentFiles {
    /// The files the providers carry,  read one at a time because a
    /// pasteboard hands them over as they are asked for.
    static func urls(from providers: [NSItemProvider]) async -> [URL] {
        var urls: [URL] = []
        for provider in providers {
            guard provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else { continue }
            if let url = await loadURL(from: provider) {
                urls.append(url)
            }
        }
        return urls
    }

    private static func loadURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                continuation.resume(returning: item as? URL)
            }
        }
    }
}

/// The composer takes files three ways:  the picker, a drop onto the
/// input, and a paste of a file from the clipboard.
struct MacAttachmentDropTarget: ViewModifier {
    @EnvironmentObject private var session: MacSession
    let target: MacSession.ComposerTarget

    func body(content: Content) -> some View {
        content
            .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                guard let ticket = session.beginAttachmentImport(to: target) else { return false }
                load(providers, for: ticket)
                return true
            }
            .onPasteCommand(of: [.fileURL]) { providers in
                guard let ticket = session.beginAttachmentImport(to: target) else { return }
                load(providers, for: ticket)
            }
    }

    private func load(_ providers: [NSItemProvider], for ticket: MacComposerAttachmentImport) {
        Task {
            let urls = await MacAttachmentFiles.urls(from: providers)
            await session.addPendingAttachments(urls, for: ticket)
        }
    }
}

/// The button that opens the file picker.
struct MacAttachButton: View {
    @EnvironmentObject private var session: MacSession
    let target: MacSession.ComposerTarget

    var body: some View {
        Button(action: pickFiles) {
            Image(systemName: "paperclip")
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
                .padding(4)
                .foregroundColor(.secondary)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Attach File")
        .help("Attach a file to the next message")
        .disabled(!session.canAttachFiles(for: target))
    }

    private func pickFiles() {
        guard session.canAttachFiles(for: target), let ticket = session.beginAttachmentImport(to: target) else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else {
            session.finishAttachmentImport(ticket)
            return
        }
        let urls = panel.urls
        Task { await session.addPendingAttachments(urls, for: ticket) }
    }
}

/// The files waiting to go out with the next message.
struct MacPendingAttachmentStrip: View {
    @EnvironmentObject private var session: MacSession
    let target: MacSession.ComposerTarget

    var body: some View {
        let attachments = session.composerDraft(for: target).attachments
        if !attachments.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { item in
                        MacPendingAttachmentChip(attachment: item) {
                            session.removePendingAttachment(item, from: target)
                        }
                        .contextMenu {
                            if session.pendingAttachmentPath(item.id, for: target) != nil {
                                Button("Copy Full Path") {
                                    guard let path = session.pendingAttachmentPath(item.id, for: target) else { return }
                                    let pasteboard = NSPasteboard.general
                                    pasteboard.prepareForNewContents(with: .currentHostOnly)
                                    pasteboard.setString(path, forType: .string)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
            }
        }
    }
}

/// One file waiting to go out:  its picture or its kind, its name, its size,
/// and the button that takes it off the shelf.
struct MacPendingAttachmentChip: View {
    let attachment: PendingChatAttachment
    let onRemove: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            if let preview = attachment.previewImageData, let picture = NSImage(data: preview) {
                Image(nsImage: picture)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
            } else {
                Image(systemName: attachment.kind == .image ? "photo" : "doc")
                    .frame(width: 22, height: 22)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 0) {
                Text(attachment.name)
                    .font(.caption)
                    .lineLimit(1)
                Text(ChatAttachments.formatSize(attachment.size))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(attachment.name)")
            .help("Remove this file")
        }
        .padding(6)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7))
    }
}

/// A picture named by the stored message on the current host.
struct MacAttachedImageView: View {
    let path: String
    let messageID: String
    let target: MacSession.ComposerTarget
    let onPreview: () -> Void
    @EnvironmentObject private var session: MacSession
    @State private var loaded: Request?
    @State private var picture: NSImage?

    private struct Request: Equatable {
        let target: MacSession.ComposerTarget
        let messageID: String
        let path: String
    }

    private var request: Request? {
        guard session.composerTarget == target, session.status.isConnected else { return nil }
        return Request(target: target, messageID: messageID, path: path)
    }

    var body: some View {
        Group {
            if loaded == request, let picture {
                Button(action: onPreview) {
                    Image(nsImage: picture)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Image Preview")
            } else if request == nil || loaded == request {
                Text("Attachment Unavailable")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.13))
                    .frame(height: 140)
                    .overlay { ProgressView() }
            }
        }
        .frame(maxWidth: 280)
        .task(id: request) {
            guard let request, loaded != request else { return }
            let data = await session.attachedImageData(at: request.path, messageID: request.messageID, for: request.target)
            guard !Task.isCancelled, self.request == request else { return }
            loaded = request
            picture = data.flatMap(NSImage.init(data:))
        }
    }
}
