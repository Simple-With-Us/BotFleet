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

private struct RecordingEditorSelection: Identifiable {
    let id = UUID()
    let edit: MacRecordingEdit
    let visit: UUID
}

struct MacSavedRecordingRow: View {
    let reference: MacSavedRecording
    let edit: MacRecordingEdit?
    @EnvironmentObject private var session: MacSession
    @State private var selection: RecordingEditorSelection?
    @State private var pendingEdit: RecordingEditorSelection?
    @State private var checkFailure: String?

    var body: some View {
        HStack(spacing: 16) {
            MacRecordingPlayback(reference: reference, suspended: selection != nil)
            if let edit, session.canEditRecording(edit, visit: session.composerNavigationRevision) {
                Button("Edit Transcript and Note…") {
                    let visit = session.composerNavigationRevision
                    guard pendingEdit == nil, session.canEditRecording(edit, visit: visit) else { return }
                    checkFailure = nil
                    pendingEdit = RecordingEditorSelection(edit: edit, visit: visit)
                }
                .disabled(pendingEdit != nil)
                .buttonStyle(.plain)
                .font(.caption)
                .help("Add a correction or a note while keeping the original recording")
                if let checkFailure {
                    Text(verbatim: checkFailure).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .task(id: pendingEdit?.id) {
            guard let request = pendingEdit else { return }
            defer { if pendingEdit?.id == request.id { pendingEdit = nil } }
            do {
                try await session.checkRecordingEdit(request.edit, visit: request.visit)
                guard !Task.isCancelled, pendingEdit?.id == request.id,
                      session.canEditRecording(request.edit, visit: request.visit) else { return }
                selection = request
            } catch NativeRecordingReviewError.importPending {
                guard !Task.isCancelled, pendingEdit?.id == request.id else { return }
                checkFailure = "Chat history is still being imported."
            } catch {
                guard !Task.isCancelled, pendingEdit?.id == request.id else { return }
                checkFailure = "This recording is unavailable for editing in the current conversation."
            }
        }
        .sheet(item: $selection) { selected in
            MacRecordingEditor(selection: selected)
        }
        .onChange(of: session.composerNavigationRevision) { _, _ in clearSelection() }
        .onChange(of: reference) { _, _ in clearSelection() }
    }

    private func clearSelection() {
        pendingEdit = nil
        selection = nil
        checkFailure = nil
    }
}

private struct MacRecordingEditor: View {
    private static let changedMessage = "The saved recording or its notes changed.\u{00A0} Copy any draft you want to keep, then reopen the recording and check the saved notes."

    let selection: RecordingEditorSelection
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var correction: String
    @State private var comment: String
    @State private var saving = false
    @State private var saveFailure: String?

    init(selection: RecordingEditorSelection) {
        self.selection = selection
        _correction = State(initialValue: selection.edit.correction)
        _comment = State(initialValue: selection.edit.comment)
    }

    var body: some View {
        let edit = selection.edit
        let current = session.canEditRecording(edit, visit: selection.visit)
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit Transcript and Note").font(.title2.weight(.semibold))
            HStack {
                Text("Original Transcript").font(.headline)
                Spacer()
                MacRecordingPlayback(reference: edit.reference, suspended: false)
            }
            ScrollView {
                Text(verbatim: edit.transcript.isEmpty ? "No speech recognized" : edit.transcript)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(height: 76)
            Text("Corrections and notes leave the original audio, transcript and chat unchanged.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            field("Correction", text: $correction)
            field("Note", text: $comment)
            if !current && !saving {
                Text(Self.changedMessage)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let saveFailure {
                Text(verbatim: saveFailure).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if saving { ProgressView().controlSize(.small).accessibilityLabel("Saving") }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button("Save") {
                    guard !saving else { return }
                    saving = true
                    saveFailure = nil
                    Task { await save() }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(saving || !current || !edit.canSave(correction: correction, comment: comment))
            }
        }
        .padding(22)
        .frame(minWidth: 450, idealWidth: 520, maxWidth: 720)
        .interactiveDismissDisabled(saving)
    }

    private func field(_ label: String, text: Binding<String>) -> some View {
        let units = text.wrappedValue.utf16.count
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(verbatim: label).font(.headline)
                Spacer()
                if units > 12_000 {
                    Text("Over the 12,000-character limit").font(.caption).foregroundStyle(.red)
                }
            }
            TextEditor(text: text)
                .font(.body)
                .frame(minHeight: 65, idealHeight: 90, maxHeight: 165)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                .accessibilityLabel(Text(verbatim: label))
                .disabled(saving)
        }
    }

    @MainActor private func save() async {
        defer { saving = false }
        do {
            try await session.saveRecordingEdit(
                selection.edit, visit: selection.visit, correction: correction, comment: comment
            )
            dismiss()
        } catch NativeRecordingReviewError.importPending {
            saveFailure = "The Mac hasn’t finished importing chat history.\u{00A0} Keep a copy of your draft before closing."
        } catch NativeRecordingReviewError.changed, is MacRecordingEditChanged {
            saveFailure = Self.changedMessage
        } catch let error as APIError where error.isConflict || error.isNotFound {
            saveFailure = Self.changedMessage
        } catch let error as APIError where error.statusCode == 400 {
            saveFailure = "The host could not accept this edit.\u{00A0} Check that it supports recording corrections."
        } catch {
            saveFailure = "Couldn’t confirm the update.\u{00A0} Check the saved note before trying again."
        }
    }
}

/// Replay the original audio associated with a saved user message.
private struct MacRecordingPlayback: View {
    let reference: MacSavedRecording
    let suspended: Bool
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
        .onChange(of: suspended) { _, paused in if paused { reset() } }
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
