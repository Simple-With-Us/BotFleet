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
    func play(_ data: Data, index: Int) {
        stop()
        do {
            let clip = try AVAudioPlayer(data: data)
            clip.delegate = finish
            clip.play()
            player = clip
            playingIndex = index
        } catch {
            player = nil
            playingIndex = nil
        }
    }

    /// Stops the clip that is playing.
    func stop() {
        player?.stop()
        player = nil
        playingIndex = nil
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
        player.play(data, index: index)
    }
}
