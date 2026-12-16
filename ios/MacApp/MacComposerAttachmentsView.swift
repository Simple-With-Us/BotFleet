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
                guard session.canStageAttachments(for: target) else { return false }
                load(providers)
                return true
            }
            .onPasteCommand(of: [.fileURL]) { providers in
                guard session.canStageAttachments(for: target) else { return }
                load(providers)
            }
    }

    private func load(_ providers: [NSItemProvider]) {
        Task {
            let urls = await MacAttachmentFiles.urls(from: providers)
            session.addPendingAttachments(urls, to: target)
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
        guard session.canAttachFiles(for: target) else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.prompt = "Attach"
        guard panel.runModal() == .OK else { return }
        session.addPendingAttachments(panel.urls, to: target)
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

/// A picture a message attached,  fetched from the harness the same way
/// the phone fetches it.
struct MacAttachedImageView: View {
    let path: String
    @EnvironmentObject private var session: MacSession
    @State private var picture: NSImage?

    var body: some View {
        Group {
            if let picture {
                Image(nsImage: picture)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.secondary.opacity(0.13))
                    .frame(height: 140)
                    .overlay { ProgressView() }
            }
        }
        .frame(maxWidth: 280)
        .task {
            guard picture == nil else { return }
            if let data = await session.attachedImageData(at: path),
               let decoded = NSImage(data: data) {
                picture = decoded
            }
        }
    }
}
