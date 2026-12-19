import CompanionCore
import SwiftUI
import UIKit

private struct OpenConversationImageKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ConversationImage.ID) -> Void)? = nil
}

extension EnvironmentValues {
    var openConversationImage: (@MainActor (ConversationImage.ID) -> Void)? {
        get { self[OpenConversationImageKey.self] }
        set { self[OpenConversationImageKey.self] = newValue }
    }
}

struct PhoneConversationImageGallery: View {
    struct Request: Identifiable {
        let id = UUID()
        let target: Session.TranscriptTarget
        let start: ConversationImage.ID
    }

    let request: Request
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var selected: ConversationImage.ID
    @State private var picture: UIImage?
    @State private var exportableOriginal: ConversationImageOriginalPreview?
    @State private var unavailable = false
    @State private var loadingEarlier = false

    init(request: Request) {
        self.request = request
        _selected = State(initialValue: request.start)
    }

    var body: some View {
        let images = session.conversationImages(in: request.target)
        let index = images.firstIndex { $0.id == selected }
        let visible = index.map { images[$0] }
        VStack(spacing: 12) {
            HStack {
                Button("Previous Image", systemImage: "chevron.left") { step(-1) }
                    .disabled(index.map { $0 == 0 } ?? true)
                Spacer()
                if let index { Text("\(index + 1) of \(images.count)").monospacedDigit() }
                Spacer()
                Button("Next Image", systemImage: "chevron.right") { step(1) }
                    .disabled(index.map { $0 + 1 == images.count } ?? true)
                if let preview = exportableOriginal {
                    let original = preview.image
                    ConversationImageOriginalSaveButton(preview: preview) {
                        exportableOriginal == preview && selected == original.id
                            && session.isCurrentConversationImageOriginal(original, in: request.target)
                    } load: {
                        await session.conversationImageOriginal(original, in: request.target)
                    }
                    .id(preview)
                }
                Button("Done") {
                    exportableOriginal = nil
                    dismiss()
                }
                .labelStyle(.titleOnly)
            }
            .labelStyle(.iconOnly)

            Group {
                if let picture, index != nil {
                    Image(uiImage: picture)
                        .resizable().scaledToFit()
                        .accessibilityLabel("Conversation Image")
                } else if unavailable || index == nil {
                    ContentUnavailableView("Image Unavailable", systemImage: "photo")
                } else {
                    ProgressView("Loading Image…")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 28).onEnded { value in
                let movement = value.translation
                guard abs(movement.width) > abs(movement.height) else { return }
                step(movement.width < 0 ? 1 : -1)
            })

            if index == 0, session.state.hasMore[request.target.threadID] == true {
                Button("Load Earlier Messages") {
                    guard !loadingEarlier else { return }
                    loadingEarlier = true
                    Task {
                        _ = await session.loadOlder(in: request.target)
                        loadingEarlier = false
                    }
                }
                .disabled(loadingEarlier)
            }
        }
        .padding(16)
        .task(id: visible) {
            guard !Task.isCancelled else { return }
            picture = nil
            exportableOriginal = nil
            unavailable = false
            if let visible { await load(visible) }
        }
    }

    private func step(_ delta: Int) {
        let images = session.conversationImages(in: request.target)
        guard let index = images.firstIndex(where: { $0.id == selected }), images.indices.contains(index + delta) else { return }
        picture = nil
        exportableOriginal = nil
        unavailable = false
        selected = images[index + delta].id
    }

    private func load(_ image: ConversationImage) async {
        guard !Task.isCancelled, selected == image.id else { return }
        let data = await session.conversationImageData(image, in: request.target)
        guard !Task.isCancelled else { return }
        let (thumbnail, preview) = await Task.detached { () -> (CGImage?, ConversationImageOriginalPreview?) in
            guard let data,
                  let thumbnail = ComposerPendingThumbnailCache.downsample(data: data, maxPixelSize: 1_920)?.cgImage
            else { return (nil, nil) }
            return (thumbnail, ConversationImageOriginalPreview(image, data: data))
        }.value
        guard !Task.isCancelled, selected == image.id, session.conversationImages(in: request.target).contains(image) else { return }
        picture = thumbnail.map { UIImage(cgImage: $0) }
        exportableOriginal = preview
        unavailable = picture == nil
    }
}
