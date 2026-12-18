// The clips of a reply the person can play, the way the phone plays them.
//
// The harness holds the request while the clip is still being made and
// answers 425 with a Retry-After,  so the fetch waits the way the
// phone's does instead of failing on the first try.

import AVFoundation
import CompanionCore
import SwiftUI

/// Tells the player when a clip has finished.
private final class MacClipFinish: NSObject, AVAudioPlayerDelegate {
    var onFinish: (() -> Void)?

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        onFinish?()
    }
}

/// The clip that is playing in the Mac window.
final class MacClipPlayer: ObservableObject {
    /// Which clip is playing,  or nil when none is.
    @Published private(set) var playingIndex: Int?
    private var player: AVAudioPlayer?
    private let finish = MacClipFinish()

    init() {
        finish.onFinish = { [weak self] in self?.stop() }
    }

    /// Plays the clip,  and stops the one that was playing.
    @discardableResult
    func play(_ data: Data, index: Int, speed: MessagePlaybackSpeed) -> Bool {
        stop()
        do {
            let clip = try AVAudioPlayer(data: data)
            clip.delegate = finish
            clip.enableRate = true
            clip.rate = speed.rate
            guard clip.play() else { return false }
            player = clip
            playingIndex = index
            return true
        } catch {
            return false
        }
    }

    func setSpeed(_ speed: MessagePlaybackSpeed) {
        player?.rate = speed.rate
    }

    /// Stops the clip that is playing.
    func stop() {
        player?.stop()
        player = nil
        playingIndex = nil
    }
}

/// Saved annotations are readable even when the audio is no longer available.
struct MacRecordingDetailsView: View {
    let details: MacRecordingDetails

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 10) {
                field("Original Transcript", details.transcript ?? "No speech recognized")
                if let correction = details.correction { field("Correction", correction) }
                if let note = details.note { field("Note", note) }
                if let translation = details.translation {
                    field(details.language.map { "Translation (\($0))" } ?? "Translation", translation)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        } label: {
            Label("Recording Details", systemImage: "text.quote")
                .font(.callout)
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(verbatim: value)
                .font(.body)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

/// Replay the original audio associated with a saved user message.
struct MacSavedRecordingRow: View {
    let reference: MacSavedRecording
    @EnvironmentObject private var session: MacSession
    @StateObject private var player = MacClipPlayer()
    @State private var request: UUID?
    @State private var unavailable = false

    private var playing: Bool { player.playingIndex != nil }
    private var action: String {
        if playing { return "Stop Recording" }
        return request == nil ? "Play Recording" : "Cancel Playback"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                if playing || request != nil {
                    reset()
                } else {
                    unavailable = false
                    request = UUID()
                }
            } label: {
                Label(action, systemImage: playing || request != nil ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.plain)
            .help("Play the original recording")

            if unavailable {
                Text("Recording unavailable")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .task(id: request) { [request] in
            guard let request else { return }
            let data = await session.savedRecordingData(for: reference)
            guard !Task.isCancelled, self.request == request else { return }
            self.request = nil
            unavailable = data.map { !player.play($0, index: 0, speed: session.messagePlaybackSpeed) } ?? true
        }
        .onChange(of: session.messagePlaybackSpeed) { _, speed in
            player.setSpeed(speed)
        }
        .onChange(of: reference) { _, _ in reset() }
        .onChange(of: session.composerTarget) { _, _ in reset() }
        .onChange(of: session.status.isConnected) { _, _ in reset() }
        .onDisappear(perform: reset)
    }

    private func reset() {
        request = nil
        unavailable = false
        player.stop()
    }
}

/// The play buttons for the clips of one message.
struct MacVoiceClipRow: View {
    let threadId: String
    let messageId: String
    let clips: [VoiceClip]
    @EnvironmentObject private var session: MacSession
    @StateObject private var player = MacClipPlayer()

    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(clips.enumerated()), id: \.offset) { index, _ in
                Button {
                    Task { await toggle(index) }
                } label: {
                    Label(
                        player.playingIndex == index ? "Stop Clip" : "Play Clip",
                        systemImage: player.playingIndex == index ? "stop.fill" : "play.fill"
                    )
                }
                .buttonStyle(.plain)
                .font(.caption)
                .accessibilityLabel(player.playingIndex == index ? "Stop Clip" : "Play Clip")
                .help("Play this reply out loud")
            }
        }
        .onChange(of: session.messagePlaybackSpeed) { _, speed in
            player.setSpeed(speed)
        }
    }

    private func toggle(_ index: Int) async {
        if player.playingIndex == index {
            player.stop()
            return
        }
        guard let data = await session.voiceClipData(
            threadId: threadId,
            messageId: messageId,
            index: index
        ) else { return }
        player.play(data, index: index, speed: session.messagePlaybackSpeed)
    }
}
