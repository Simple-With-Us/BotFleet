import CompanionCore
import CoreGraphics
import SwiftUI

struct MacConversationImageGallery: View {
    struct Request: Identifiable {
        let id = UUID()
        let target: MacSession.ComposerTarget
        let start: ConversationImage.ID
    }

    let request: Request
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var selected: ConversationImage.ID
    @State private var picture: CGImage?
    @State private var exportableOriginal: ConversationImageOriginalPreview?
    @State private var unavailable = false

    init(request: Request) {
        self.request = request
        _selected = State(initialValue: request.start)
    }

    var body: some View {
        let images = session.conversationImages(for: request.target)
        let index = images.firstIndex { $0.id == selected }
        let visible = index.map { images[$0] }
        VStack(spacing: 12) {
            HStack {
                Button("Previous Image", systemImage: "chevron.left") { step(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                    .disabled(index.map { $0 == 0 } ?? true)
                Spacer()
                if let index { Text("\(index + 1) of \(images.count)").monospacedDigit() }
                Spacer()
                Button("Next Image", systemImage: "chevron.right") { step(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                    .disabled(index.map { $0 + 1 == images.count } ?? true)
                if let preview = exportableOriginal {
                    let original = preview.image
                    ConversationImageOriginalSaveButton(preview: preview) {
                        exportableOriginal == preview && selected == original.id
                            && session.isCurrentConversationImageOriginal(original, for: request.target)
                    } load: {
                        await session.conversationImageOriginal(original, for: request.target)
                    }
                    .id(preview)
                }
                Button("Done") {
                    exportableOriginal = nil
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            Group {
                if let picture, index != nil {
                    Image(picture, scale: 1, label: Text("Conversation Image"))
                        .resizable().scaledToFit()
                } else if unavailable || index == nil {
                    ContentUnavailableView("Image Unavailable", systemImage: "photo")
                } else {
                    ProgressView("Loading Image…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if index == 0, session.state.hasMore[request.target.threadId] == true {
                if let error = session.olderTranscriptErrors[request.target.threadId] {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
                Button("Load Earlier Messages") {
                    Task { _ = await session.loadOlderTranscript(for: request.target) }
                }
                .disabled(session.loadingOlderTranscripts.contains(request.target.threadId))
            }
        }
        .padding(16)
        .frame(minWidth: 480, idealWidth: 720, minHeight: 360, idealHeight: 540)
        .task(id: visible) {
            guard !Task.isCancelled else { return }
            picture = nil
            exportableOriginal = nil
            unavailable = false
            if let visible { await load(visible) }
        }
    }

    private func step(_ delta: Int) {
        let images = session.conversationImages(for: request.target)
        guard let index = images.firstIndex(where: { $0.id == selected }), images.indices.contains(index + delta) else { return }
        picture = nil
        exportableOriginal = nil
        unavailable = false
        selected = images[index + delta].id
    }

    private func load(_ image: ConversationImage) async {
        guard !Task.isCancelled, selected == image.id else { return }
        let data = await session.conversationImageData(image, for: request.target)
        guard !Task.isCancelled else { return }
        let (thumbnail, preview) = await Task.detached { () -> (CGImage?, ConversationImageOriginalPreview?) in
            guard let data,
                  let thumbnail = ComposerPendingThumbnailCache.downsample(data: data, maxPixelSize: 1_920)?.cgImage
            else { return (nil, nil) }
            return (thumbnail, ConversationImageOriginalPreview(image, data: data))
        }.value
        guard !Task.isCancelled, selected == image.id,
              session.conversationImages(for: request.target).contains(image) else { return }
        picture = thumbnail
        exportableOriginal = preview
        unavailable = picture == nil
    }
}
