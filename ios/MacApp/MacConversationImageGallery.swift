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
    @State private var unavailable = false

    init(request: Request) {
        self.request = request
        _selected = State(initialValue: request.start)
    }

    var body: some View {
        let images = session.conversationImages(for: request.target)
        let index = images.firstIndex { $0.id == selected }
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
                Button("Done") { dismiss() }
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
                Button("Load Earlier Messages") {
                    Task { _ = await session.loadOlderTranscript(for: request.target) }
                }
                .disabled(session.loadingOlderTranscripts.contains(request.target.threadId))
            }
        }
        .padding(16)
        .frame(minWidth: 480, idealWidth: 720, minHeight: 360, idealHeight: 540)
        .task(id: selected) { await load(selected) }
    }

    private func step(_ delta: Int) {
        let images = session.conversationImages(for: request.target)
        guard let index = images.firstIndex(where: { $0.id == selected }), images.indices.contains(index + delta) else { return }
        picture = nil
        unavailable = false
        selected = images[index + delta].id
    }

    private func load(_ id: ConversationImage.ID) async {
        guard let image = session.conversationImages(for: request.target).first(where: { $0.id == id }) else { return }
        let data = await session.conversationImageData(image, for: request.target)
        guard !Task.isCancelled else { return }
        let thumbnail = await Task.detached {
            data.flatMap { ComposerPendingThumbnailCache.downsample(data: $0, maxPixelSize: 1_920)?.cgImage }
        }.value
        guard !Task.isCancelled, selected == id, session.conversationImages(for: request.target).contains(image) else { return }
        picture = thumbnail
        unavailable = picture == nil
    }
}
