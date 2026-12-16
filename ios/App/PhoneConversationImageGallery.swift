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
    @State private var unavailable = false
    @State private var loadingEarlier = false

    init(request: Request) {
        self.request = request
        _selected = State(initialValue: request.start)
    }

    var body: some View {
        let images = session.conversationImages(in: request.target)
        let index = images.firstIndex { $0.id == selected }
        VStack(spacing: 12) {
            HStack {
                Button("Previous Image", systemImage: "chevron.left") { step(-1) }
                    .disabled(index.map { $0 == 0 } ?? true)
                Spacer()
                if let index { Text("\(index + 1) of \(images.count)").monospacedDigit() }
                Spacer()
                Button("Next Image", systemImage: "chevron.right") { step(1) }
                    .disabled(index.map { $0 + 1 == images.count } ?? true)
                Button("Done") { dismiss() }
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
        .task(id: selected) { await load(selected) }
    }

    private func step(_ delta: Int) {
        let images = session.conversationImages(in: request.target)
        guard let index = images.firstIndex(where: { $0.id == selected }), images.indices.contains(index + delta) else { return }
        picture = nil
        unavailable = false
        selected = images[index + delta].id
    }

    private func load(_ id: ConversationImage.ID) async {
        guard let image = session.conversationImages(in: request.target).first(where: { $0.id == id }) else { return }
        let data = await session.conversationImageData(image, in: request.target)
        guard !Task.isCancelled else { return }
        let thumbnail = await Task.detached {
            data.flatMap { ComposerPendingThumbnailCache.downsample(data: $0, maxPixelSize: 1_920)?.cgImage }
        }.value
        guard !Task.isCancelled, selected == id, session.conversationImages(in: request.target).contains(image) else { return }
        picture = thumbnail.map { UIImage(cgImage: $0) }
        unavailable = picture == nil
    }
}
