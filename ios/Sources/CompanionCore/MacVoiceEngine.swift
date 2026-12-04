// Native macOS voice capture, live call, and speech synthesis engine (BF-2483).
//
// Implements Option A's native AVAudioEngine + SFSpeechRecognizer capture
// pipeline, AVSpeechSynthesizer (including Personal Voice fallback), and
// streaming TTS playback over URLSession.  The state machine is deterministic
// and synchronous so `swift test` can verify every permission race, route
// change, echo suppression transition, and retry ceiling without opening a
// physical hardware microphone.
import Foundation
#if os(macOS)
import AVFoundation
import Darwin
import Speech
#endif

/// Controls shown during an active live voice call.
public enum MacLiveCallControlLabels {
    public static let mute = "Mute"
    public static let speaker = "Speaker"
    public static let endCall = "End Call"

    public static let all: [String] = [mute, speaker, endCall]
}

/// Operating mode for macOS voice capture.
public enum MacVoiceMode: Equatable, Sendable {
    /// Dictating into the message composer.  Has no silence timeout, ends only
    /// on explicit stop, replaces partial transcripts in place after the frozen
    /// base draft, and never auto-sends.
    case composerDictation
    /// Full-duplex live call with a bot.  A short silence pause commits the
    /// user's spoken turn automatically.
    case liveCall(botName: String, isMuted: Bool, isSpeakerOn: Bool)

    public var isCall: Bool {
        if case .liveCall = self { return true }
        return false
    }

    public var controlLabels: [String] {
        switch self {
        case .composerDictation:
            return []
        case .liveCall:
            return MacLiveCallControlLabels.all
        }
    }
}

/// What a tap on the microphone button actually did.
public enum MacMicTapOutcome: Equatable, Sendable {
    /// A new capture attempt started; the attempt token completes it.
    case startedCapture(attemptId: UUID)
    /// A pending start was cancelled before the microphone ever opened.
    case cancelledPendingStart
    /// An active capture stopped cleanly and kept its draft.
    case stoppedCapture
}

/// Why a capture ended without the user asking for it.
///
/// The capture stack reports its own endings, because a recognizer that
/// fails or finishes leaves the microphone closed on its own:  nobody taps
/// the button, so nobody else would notice that the recording state is
/// stale.
public enum MacVoiceCaptureEnd: Equatable, Sendable {
    /// The recognizer failed mid-session.  The engine reports the voice
    /// failure and releases the microphone.
    case recognitionFailed
    /// The recognizer produced its final transcript and ended the session.
    /// The engine returns to idle and keeps the transcript.
    case completed
}

/// Recoverable and unrecoverable voice failures with exact product copy.
public enum MacVoiceFailure: Equatable, Sendable {
    case microphoneRefused(isCall: Bool)
    case speechRecognitionRefused(isCall: Bool)
    case noMicrophoneAvailable
    case languageNotSupported
    case microphoneBusy
    case recognitionFailedMidSession
    case playbackFailed

    public static let openSettingsActionTitle = "Open Settings"

    /// Exact human-facing copy for the failure banner.  Sentences are
    /// separated by a no-break space and a normal space, per the fleet copy
    /// standard, so the gap survives the renderer.
    public var message: String {
        switch self {
        case .microphoneRefused(let isCall):
            if isCall {
                return "Calls need Microphone access.\u{00A0} Enable it in System Settings, then try again."
            }
            return "Dictation needs Microphone access.\u{00A0} Enable it in System Settings, then try again."
        case .speechRecognitionRefused(let isCall):
            if isCall {
                return "Calls need Speech Recognition access.\u{00A0} Enable it in System Settings, then try again."
            }
            return "Dictation needs Speech Recognition access.\u{00A0} Enable it in System Settings, then try again."
        case .noMicrophoneAvailable:
            return "No microphone found.\u{00A0} Connect a microphone, then try again."
        case .languageNotSupported:
            return "Dictation isn't available for this language.\u{00A0} Choose a different language in Settings."
        case .microphoneBusy:
            return "Couldn't start the microphone.\u{00A0} Check that no other app is using it, then try again."
        case .recognitionFailedMidSession:
            return "Couldn't transcribe that.\u{00A0} Your draft is unchanged."
        case .playbackFailed:
            return "Couldn't play the voice.\u{00A0} The reply is shown as text instead."
        }
    }

    /// Whether this failure offers an `"Open Settings"` button.
    public var showsOpenSettingsAction: Bool {
        switch self {
        case .microphoneRefused, .speechRecognitionRefused, .languageNotSupported:
            return true
        case .noMicrophoneAvailable, .microphoneBusy, .recognitionFailedMidSession, .playbackFailed:
            return false
        }
    }

    /// Action button label when settings navigation applies.
    public var actionButtonTitle: String? {
        showsOpenSettingsAction ? Self.openSettingsActionTitle : nil
    }

    /// System Settings or app Settings URL for resolving the failure.
    public var settingsURL: URL? {
        switch self {
        case .microphoneRefused:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .speechRecognitionRefused:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")
        case .languageNotSupported:
            return URL(string: "botfleet://settings/voice")
        case .noMicrophoneAvailable, .microphoneBusy, .recognitionFailedMidSession, .playbackFailed:
            return nil
        }
    }
}

/// State of the macOS voice capture state machine.
public enum MacVoiceCaptureState: Equatable, Sendable {
    case idle
    case starting
    case recording(level: Float, partialTranscript: String, mode: MacVoiceMode)
    case paused(reason: String)
    case failed(MacVoiceFailure)

    /// Exact product copy when capture is paused.
    public static let pausedBannerCopy = "Listening paused.\u{00A0} Select to resume when you're ready."

    /// VoiceOver accessibility label for the current capture state.
    public var accessibilityLabel: String {
        switch self {
        case .idle:
            return "Dictate Message"
        case .starting:
            return "Starting microphone"
        case .recording:
            return "Listening"
        case .paused:
            return "Listening paused"
        case .failed(let failure):
            return failure.message
        }
    }

    /// Whether the UI should render a static indicator instead of an animated
    /// waveform or pulsing ring when Reduced Motion is enabled.
    public func usesStaticIndicator(reduceMotion: Bool) -> Bool {
        if reduceMotion { return true }
        switch self {
        case .recording:
            return false
        case .idle, .starting, .paused, .failed:
            return true
        }
    }
}

/// Resolution result when choosing a voice for `AVSpeechSynthesizer`.
public struct MacResolvedSynthesisVoice: Equatable, Sendable {
    public enum Source: String, Equatable, Sendable {
        case personalVoice
        case systemVoice
        case systemDefault
    }

    public let identifier: String?
    public let source: Source

    public init(identifier: String?, source: Source) {
        self.identifier = identifier
        self.source = source
    }
}

/// Native macOS voice capture and synthesis coordinator.
public final class MacVoiceEngine: @unchecked Sendable {
    public static let maxAutoRetryAttempts = 2

    public private(set) var state: MacVoiceCaptureState = .idle
    /// The composer text frozen at the moment capture started.
    public private(set) var frozenBaseDraft: String = ""
    /// The live composer text combining `frozenBaseDraft` and the latest partial.
    public private(set) var currentDraft: String = ""
    /// Ephemeral banner announced when the audio input route changes mid-session.
    public private(set) var routeBanner: String?
    /// Consecutive failed start attempts, capped at `maxAutoRetryAttempts` for auto-retry.
    public private(set) var consecutiveFailedStarts: Int = 0
    /// Whether the physical or simulated microphone input node is currently open.
    public private(set) var isMicrophoneHardwareOpen: Bool = false
    /// Whether bot TTS / audio reply playback is currently speaking.
    public private(set) var isBotPlaybackActive: Bool = false
    /// Set to true when starting capture automatically paused active bot playback
    /// so the microphone never transcribes the bot's own voice.
    public private(set) var isPlaybackPausedForEchoSuppression: Bool = false
    /// Spoken turns committed by silence pauses during a `.liveCall` session.
    public private(set) var committedLiveCallTurns: [String] = []
    /// Messages that fell back to text display because voice playback failed.
    public private(set) var textFallbackMessageIds: [String] = []
    /// The most recent recognizer partial, kept separately from `currentDraft`
    /// so a pause can resume without rebasing the frozen draft on itself.
    public private(set) var lastPartialTranscript: String = ""
    /// What the last microphone tap did, so the caller can decide what the
    /// composer should show next.
    public private(set) var lastTapOutcome: MacMicTapOutcome?

    private var activeStartAttemptId: UUID?
    private var pendingMode: MacVoiceMode = .composerDictation

    #if os(macOS)
    private lazy var synthesizer = AVSpeechSynthesizer()
    #endif

    public init() {}

    /// Whether an automatic retry is still permitted before requiring an
    /// explicit tap from the user.
    public var canAutoRetry: Bool {
        consecutiveFailedStarts < Self.maxAutoRetryAttempts
    }

    // MARK: - Capture Lifecycle & Permission Race Guard

    /// Handles a tap on the microphone / call button and returns the new
    /// attempt token, or `nil` when the tap cancelled a pending start or
    /// stopped an active capture.
    @discardableResult
    public func tapMicrophoneButton(
        mode: MacVoiceMode = .composerDictation,
        currentDraft: String = ""
    ) -> UUID? {
        guard case .startedCapture(let attemptId) = tapMicrophoneButtonReportingOutcome(
            mode: mode,
            currentDraft: currentDraft
        ) else {
            return nil
        }
        return attemptId
    }

    /// Handles a tap on the microphone / call button and reports what it did.
    ///
    /// - When `.idle`, `.paused`, or `.failed`: transitions to `.starting`,
    ///   freezes `currentDraft`, and reports `.startedCapture`.
    /// - When `.starting`: a second tap cancels the pending start immediately
    ///   and reports `.cancelledPendingStart`.  A late permission grant
    ///   arriving for that cancelled attempt will NEVER open the microphone.
    /// - When `.recording`: stops capture cleanly and reports
    ///   `.stoppedCapture`, keeping `currentDraft` in the composer without
    ///   auto-sending.
    @discardableResult
    public func tapMicrophoneButtonReportingOutcome(
        mode: MacVoiceMode = .composerDictation,
        currentDraft: String = ""
    ) -> MacMicTapOutcome {
        switch state {
        case .starting:
            cancelPendingStart()
            // The pending start is cancelled with the caller's current text,
            // so the engine's snapshot never stays behind the composer.
            self.currentDraft = currentDraft
            lastTapOutcome = .cancelledPendingStart
            return .cancelledPendingStart
        case .recording:
            stopCapture()
            lastTapOutcome = .stoppedCapture
            return .stoppedCapture
        case .idle, .paused, .failed:
            let attemptId = beginStart(mode: mode, currentDraft: currentDraft, isExplicitUserTap: true)
            lastTapOutcome = .startedCapture(attemptId: attemptId)
            return .startedCapture(attemptId: attemptId)
        }
    }

    /// The composer text to show after a microphone tap.
    ///
    /// The caller's draft is the truth, because the composer is live while
    /// dictation runs:  the partials stream into it, and anything the user
    /// typed after the last partial belongs to them.  The engine's own draft
    /// is rebased on the frozen base, so returning it would silently discard
    /// the text typed during dictation — the same reason a cancelled pending
    /// start keeps the caller's draft verbatim.
    public func composerDraftAfterTap(incomingDraft: String) -> String {
        switch lastTapOutcome {
        case .cancelledPendingStart, .stoppedCapture:
            return incomingDraft
        case .startedCapture, .none:
            return currentDraft
        }
    }

    /// The composer text to show right now while composer dictation runs,
    /// and `nil` in every other mode.
    ///
    /// The Electron composer streams partials into the input as they arrive
    /// (the text typed before the microphone went on, then the latest
    /// partial), so the Mac mirrors the same text into its composer while
    /// the microphone is open.
    public var liveComposerDraft: String? {
        guard case .recording(_, _, .composerDictation) = state else { return nil }
        return currentDraft
    }

    /// Enters `.starting` while permissions and audio hardware warm up.
    /// The composer draft is held unchanged.
    @discardableResult
    public func beginStart(
        mode: MacVoiceMode = .composerDictation,
        currentDraft: String = "",
        isExplicitUserTap: Bool = true
    ) -> UUID {
        if isExplicitUserTap {
            // An explicit user tap after a 2-strike stop resets the auto-retry counter
            // if the user is manually initiating a fresh attempt.
            if consecutiveFailedStarts >= Self.maxAutoRetryAttempts {
                consecutiveFailedStarts = 0
            }
        }
        let attemptId = UUID()
        activeStartAttemptId = attemptId
        pendingMode = mode
        frozenBaseDraft = currentDraft
        self.currentDraft = currentDraft
        lastPartialTranscript = ""
        routeBanner = nil
        isMicrophoneHardwareOpen = false
        state = .starting
        return attemptId
    }

    /// Cancels an in-flight `.starting` transition before permission sheets
    /// finish.  Any late permission callback for the cancelled attempt is
    /// ignored and never opens the microphone.
    public func cancelPendingStart() {
        activeStartAttemptId = nil
        isMicrophoneHardwareOpen = false
        state = .idle
    }

    /// Completes a `.starting` transition once permission and hardware checks return.
    ///
    /// If the user already cancelled the start (or another attempt superseded
    /// `attemptId`), this method returns `false` and NEVER opens the microphone.
    @discardableResult
    public func completeStartPermissionGrant(
        attemptId: UUID? = nil,
        micGranted: Bool,
        speechGranted: Bool,
        hasInputDevice: Bool = true,
        localeSupported: Bool = true,
        micBusy: Bool = false
    ) -> Bool {
        guard state == .starting, let activeId = activeStartAttemptId else {
            isMicrophoneHardwareOpen = false
            return false
        }
        if let attemptId, attemptId != activeId {
            isMicrophoneHardwareOpen = false
            return false
        }

        activeStartAttemptId = nil
        let isCall = pendingMode.isCall

        guard micGranted else {
            return recordStartFailure(.microphoneRefused(isCall: isCall))
        }
        guard speechGranted else {
            return recordStartFailure(.speechRecognitionRefused(isCall: isCall))
        }
        guard hasInputDevice else {
            return recordStartFailure(.noMicrophoneAvailable)
        }
        guard localeSupported else {
            return recordStartFailure(.languageNotSupported)
        }
        guard !micBusy else {
            return recordStartFailure(.microphoneBusy)
        }

        // Echo suppression: if bot playback is currently speaking, pause it
        // before opening the input node so the bot never transcribes itself.
        if isBotPlaybackActive {
            isBotPlaybackActive = false
            isPlaybackPausedForEchoSuppression = true
            #if os(macOS)
            if synthesizer.isSpeaking {
                synthesizer.pauseSpeaking(at: .immediate)
            }
            #endif
        }

        consecutiveFailedStarts = 0
        isMicrophoneHardwareOpen = true
        state = .recording(level: 0.0, partialTranscript: "", mode: pendingMode)
        return true
    }

    @discardableResult
    private func recordStartFailure(_ failure: MacVoiceFailure) -> Bool {
        consecutiveFailedStarts += 1
        isMicrophoneHardwareOpen = false
        state = .failed(failure)
        return false
    }

    /// Attempts an automatic retry after a transient start failure.
    /// Stops auto-retrying after 2 consecutive failed starts and waits for an
    /// explicit tap.
    @discardableResult
    public func attemptAutoRetry() -> UUID? {
        guard canAutoRetry else {
            return nil
        }
        return beginStart(mode: pendingMode, currentDraft: currentDraft, isExplicitUserTap: false)
    }

    // MARK: - Partial Transcripts & Turn Boundaries

    /// Delivers an updated partial transcript from `SFSpeechRecognizer`.
    ///
    /// In `.composerDictation`, each partial replaces the previous partial in
    /// place after `frozenBaseDraft` (`Dictation.draft(base:transcript:)`).
    /// Nothing is ever sent automatically.
    public func receivePartialTranscript(_ partial: String, audioLevel: Float = 0.5) {
        guard case .recording(_, _, let mode) = state else { return }
        let clampedLevel = min(max(audioLevel, 0.0), 1.0)
        state = .recording(level: clampedLevel, partialTranscript: partial, mode: mode)
        lastPartialTranscript = partial

        switch mode {
        case .composerDictation:
            currentDraft = Dictation.draft(base: frozenBaseDraft, transcript: partial)
        case .liveCall:
            currentDraft = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Handles a short silence pause detected on the input stream.
    ///
    /// - In `.composerDictation`: ignored (composer dictation has no silence
    ///   timeout and ends only on an explicit stop).
    /// - In `.liveCall`: ends the current user turn, commits the non-empty
    ///   transcript to `committedLiveCallTurns`, and resets the partial buffer
    ///   for the next spoken turn.
    @discardableResult
    public func handleSilencePause() -> String? {
        guard case .recording(_, let partial, let mode) = state else { return nil }
        switch mode {
        case .composerDictation:
            return nil
        case .liveCall(let botName, let isMuted, let isSpeakerOn):
            let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            committedLiveCallTurns.append(trimmed)
            currentDraft = ""
            lastPartialTranscript = ""
            state = .recording(
                level: 0.0,
                partialTranscript: "",
                mode: .liveCall(botName: botName, isMuted: isMuted, isSpeakerOn: isSpeakerOn)
            )
            return trimmed
        }
    }

    /// Toggles mute during an active `.liveCall`.
    public func setLiveCallMuted(_ isMuted: Bool) {
        guard case .recording(let level, let partial, .liveCall(let botName, _, let isSpeakerOn)) = state else {
            return
        }
        let nextMode = MacVoiceMode.liveCall(botName: botName, isMuted: isMuted, isSpeakerOn: isSpeakerOn)
        pendingMode = nextMode
        state = .recording(level: isMuted ? 0.0 : level, partialTranscript: partial, mode: nextMode)
    }

    /// Toggles speaker output during an active `.liveCall`.
    public func setLiveCallSpeakerOn(_ isSpeakerOn: Bool) {
        guard case .recording(let level, let partial, .liveCall(let botName, let isMuted, _)) = state else {
            return
        }
        let nextMode = MacVoiceMode.liveCall(botName: botName, isMuted: isMuted, isSpeakerOn: isSpeakerOn)
        pendingMode = nextMode
        state = .recording(level: level, partialTranscript: partial, mode: nextMode)
    }

    /// Stops capture explicitly.  In `.composerDictation`, the composed
    /// `currentDraft` stays in the text field and is never auto-sent.
    public func stopCapture() {
        activeStartAttemptId = nil
        isMicrophoneHardwareOpen = false
        state = .idle
    }

    // MARK: - Pause, Interruption & Mid-Session Failure

    /// Pauses listening with the exact product copy:
    /// `"Listening paused.\u{00A0} Select to resume when you're ready."`
    public func pauseCapture() {
        activeStartAttemptId = nil
        isMicrophoneHardwareOpen = false
        state = .paused(reason: MacVoiceCaptureState.pausedBannerCopy)
    }

    /// Called when a system audio interruption ends.  Paused capture NEVER
    /// resumes on its own; it waits for an explicit user tap.
    public func handleAudioInterruptionEnded() {
        // Deliberate no-op when paused: never auto-resumes microphone capture
        // without the user's explicit tap.
    }

    /// Resumes capture from `.paused` only when the user explicitly taps to resume.
    ///
    /// The frozen base draft is NEVER rebased here:  it still holds the text
    /// from before dictation started, and rebasing it on the current draft
    /// would append the next cumulative recognizer result to text that already
    /// contains the spoken words, duplicating them.
    @discardableResult
    public func resumeFromPause() -> Bool {
        guard case .paused = state else { return false }
        isMicrophoneHardwareOpen = true
        state = .recording(level: 0.0, partialTranscript: lastPartialTranscript, mode: pendingMode)
        currentDraft = draftFromFrozenBaseAndLastPartial()
        return true
    }

    /// Rebuilds the composer draft from the frozen base and the last partial.
    private func draftFromFrozenBaseAndLastPartial() -> String {
        switch pendingMode {
        case .composerDictation:
            return Dictation.draft(base: frozenBaseDraft, transcript: lastPartialTranscript)
        case .liveCall:
            return lastPartialTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    /// Handles a speech recognizer error mid-session.  Restores `currentDraft`
    /// to `frozenBaseDraft` so the user's draft is unchanged.
    public func handleMidSessionRecognitionFailure() {
        activeStartAttemptId = nil
        isMicrophoneHardwareOpen = false
        currentDraft = frozenBaseDraft
        state = .failed(.recognitionFailedMidSession)
    }

    /// Leaves the recording state when the capture stack ends on its own.
    ///
    /// A recognizer that fails or finishes closes the microphone without a
    /// tap, so the engine has to hear about it:  otherwise the UI keeps
    /// showing a recording that no longer exists, with the microphone
    /// hardware still marked open.
    public func handleCaptureEnded(_ end: MacVoiceCaptureEnd) {
        switch end {
        case .recognitionFailed:
            handleMidSessionRecognitionFailure()
        case .completed:
            stopCapture()
        }
    }

    // MARK: - Audio Route Changes

    /// Handles a macOS CoreAudio / AVAudioEngine input device route change.
    ///
    /// - If the new route has an input device, continues recording on the new
    ///   device and sets `routeBanner` to `"Now using <Device Name>."`.
    /// - If the new route has no input device, closes the microphone and
    ///   transitions to `.failed(.noMicrophoneAvailable)`.
    public func handleRouteChange(newDeviceName: String?, hasInput: Bool) {
        guard hasInput, let rawName = newDeviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !rawName.isEmpty else {
            activeStartAttemptId = nil
            isMicrophoneHardwareOpen = false
            routeBanner = nil
            state = .failed(.noMicrophoneAvailable)
            return
        }
        routeBanner = "Now using \(rawName)."
    }

    // MARK: - Bot Playback, Personal Voice & Streaming TTS

    /// Marks bot voice playback as active.  If microphone capture is currently
    /// recording, playback is suppressed or capture pauses playback echo.
    public func startBotPlayback() {
        isPlaybackPausedForEchoSuppression = false
        isBotPlaybackActive = true
    }

    /// Stops bot voice playback cleanly.
    public func stopBotPlayback() {
        isBotPlaybackActive = false
        #if os(macOS)
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        #endif
    }

    /// Handles a TTS synthesis or audio playback failure by surfacing
    /// `"Couldn't play the voice.\u{00A0} The reply is shown as text instead."` and
    /// recording the message ID so the transcript shows the text reply.
    ///
    /// A playback failure during an active capture NEVER clobbers the capture
    /// state machine:  the microphone stays open and later partials keep
    /// arriving.
    public func handlePlaybackFailure(forMessageId messageId: String? = nil) {
        isBotPlaybackActive = false
        if let messageId {
            textFallbackMessageIds.append(messageId)
        }
        if case .recording = state {
            return
        }
        isMicrophoneHardwareOpen = false
        state = .failed(.playbackFailed)
    }

    /// Resolves the `AVSpeechSynthesisVoice` identifier to use, honoring
    /// Personal Voice when authorized and falling back cleanly to a system
    /// voice when Personal Voice permission is denied or unavailable.
    public static func resolveSynthesisVoice(
        requestedVoiceId: String?,
        personalVoiceAuthorized: Bool,
        availableVoiceIds: Set<String>,
        fallbackSystemVoiceId: String? = nil
    ) -> MacResolvedSynthesisVoice {
        guard let requested = requestedVoiceId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !requested.isEmpty else {
            return MacResolvedSynthesisVoice(identifier: fallbackSystemVoiceId, source: .systemDefault)
        }

        if PersonalVoiceContract.isPersonalVoice(requested) {
            let rawId = PersonalVoiceContract.rawIdentifier(requested)
            if personalVoiceAuthorized, availableVoiceIds.contains(rawId) {
                return MacResolvedSynthesisVoice(identifier: rawId, source: .personalVoice)
            }
            // Personal Voice denied or missing on this Mac: fall back cleanly
            // to the system voice without failing the turn.
            return MacResolvedSynthesisVoice(identifier: fallbackSystemVoiceId, source: .systemDefault)
        }

        if availableVoiceIds.contains(requested) {
            return MacResolvedSynthesisVoice(identifier: requested, source: .systemVoice)
        }
        return MacResolvedSynthesisVoice(identifier: fallbackSystemVoiceId, source: .systemDefault)
    }

    #if os(macOS)
    /// Speaks text using `AVSpeechSynthesizer`, selecting Personal Voice when
    /// authorized or falling back to the system voice.
    public func synthesizeSpeech(
        _ text: String,
        requestedVoiceId: String? = nil,
        personalVoiceAuthorized: Bool = false
    ) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let availableIds = Set(AVSpeechSynthesisVoice.speechVoices().map(\.identifier))
        let resolved = Self.resolveSynthesisVoice(
            requestedVoiceId: requestedVoiceId,
            personalVoiceAuthorized: personalVoiceAuthorized,
            availableVoiceIds: availableIds
        )
        let utterance = AVSpeechUtterance(string: text)
        if let identifier = resolved.identifier,
           let voice = AVSpeechSynthesisVoice(identifier: identifier) {
            utterance.voice = voice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: Locale.current.identifier)
        }
        startBotPlayback()
        synthesizer.speak(utterance)
    }
    #endif

    /// Streams TTS audio bytes over `URLSession.bytes(from:)`, invoking
    /// `onChunk` as chunks arrive so playback starts before the full clip finishes.
    public func streamTTSAudio(
        from url: URL,
        session: URLSession = .shared,
        chunkSize: Int = 4096,
        onChunk: @Sendable (Data) -> Void
    ) async throws -> Int {
        startBotPlayback()
        do {
            let (bytes, response) = try await session.bytes(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                handlePlaybackFailure()
                throw URLError(.badServerResponse)
            }
            var buffer = Data()
            buffer.reserveCapacity(max(chunkSize, 1024))
            var totalBytes = 0
            for try await byte in bytes {
                buffer.append(byte)
                totalBytes += 1
                if buffer.count >= chunkSize {
                    onChunk(buffer)
                    buffer.removeAll(keepingCapacity: true)
                }
            }
            if !buffer.isEmpty {
                onChunk(buffer)
            }
            return totalBytes
        } catch {
            handlePlaybackFailure()
            throw error
        }
    }
}

#if os(macOS)
/// Bridges the deterministic `MacVoiceEngine` state machine to the real macOS
/// capture stack:  `AVAudioEngine` opens the input node and `SFSpeechRecognizer`
/// produces the partial transcripts.
///
/// The engine itself stays synchronous and testable;  every hardware and
/// permission question is answered here and reported back as a plain outcome,
/// so the state machine never has to know about AVFoundation.
public final class MacVoiceCaptureCoordinator: @unchecked Sendable {
    /// What the system said about microphone, speech, and hardware access.
    public struct PermissionOutcome: Sendable {
        public var micGranted: Bool
        public var speechGranted: Bool
        public var hasInputDevice: Bool
        public var localeSupported: Bool
        public var micBusy: Bool

        public init(
            micGranted: Bool,
            speechGranted: Bool,
            hasInputDevice: Bool,
            localeSupported: Bool = true,
            micBusy: Bool = false
        ) {
            self.micGranted = micGranted
            self.speechGranted = speechGranted
            self.hasInputDevice = hasInputDevice
            self.localeSupported = localeSupported
            self.micBusy = micBusy
        }
    }

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var isInputTapInstalled = false
    private let onPartialTranscript: @Sendable (String, Float) -> Void
    private let onRecognitionEnded: @Sendable (MacVoiceCaptureEnd) -> Void
    /// Guards the one-shot ending, so the cancellation an ending triggers
    /// never reports a second one.
    private let endLock = NSLock()
    private var hasEnded = false

    public init(
        onPartialTranscript: @escaping @Sendable (String, Float) -> Void,
        onRecognitionEnded: @escaping @Sendable (MacVoiceCaptureEnd) -> Void = { _ in }
    ) {
        self.onPartialTranscript = onPartialTranscript
        self.onRecognitionEnded = onRecognitionEnded
    }

    /// Whether the running bundle declares the microphone usage description
    /// macOS requires before it will show the permission prompt.
    ///
    /// A bundle without it is TERMINATED by the system the moment capture is
    /// requested, so the coordinator refuses to ask and reports a refusal
    /// instead of taking the whole app down with it.
    public static var microphoneUsageDescriptionDeclared: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil
    }

    /// Whether the running bundle declares the speech-recognition usage
    /// description macOS requires before it will show the permission prompt.
    public static var speechUsageDescriptionDeclared: Bool {
        Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil
    }

    /// Whether this process may raise a privacy prompt itself (BF-2743).
    ///
    /// TCC reads the usage descriptions of the RESPONSIBLE process, not of the
    /// running bundle.  When another app's process tree starts BotFleet (an
    /// agent harness, a terminal, an IDE), that app stays responsible, and a
    /// prompt it has no usage description for aborts BotFleet with
    /// `__TCC_CRASHING_DUE_TO_PRIVACY_VIOLATION__` even though BotFleet's own
    /// Info.plist declares the string.  BOTFLEET-87 was this:  the build ran
    /// inside ZCode's coalition, and ZCode declares no speech-recognition
    /// string.  A status that is already decided is still read, because only
    /// the prompt itself aborts;  an undecided one is reported as a refusal
    /// until BotFleet is opened from Finder, the Dock or `open`.
    public static var isOwnResponsibleProcess: Bool {
        mayPromptForPrivacyAccess(responsiblePid: responsibleProcessId(), ownPid: getpid())
    }

    /// The pure rule behind `isOwnResponsibleProcess`:  prompt only when this
    /// process is its own responsible process.  An unknown answer (the lookup
    /// is missing or fails) keeps today's behaviour and allows the prompt.
    public static func mayPromptForPrivacyAccess(responsiblePid: pid_t?, ownPid: pid_t) -> Bool {
        guard let responsiblePid, responsiblePid > 0 else { return true }
        return responsiblePid == ownPid
    }

    /// Asks libquarantine's `responsibility_get_pid_responsible_for_pid` which
    /// process TCC will hold responsible for this one.  The symbol is looked
    /// up at run time, so a system without it answers `nil`.
    private static func responsibleProcessId() -> pid_t? {
        typealias ResponsibleFor = @convention(c) (pid_t) -> pid_t
        let defaultHandle = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let symbol = dlsym(defaultHandle, "responsibility_get_pid_responsible_for_pid") else {
            return nil
        }
        let responsibleFor = unsafeBitCast(symbol, to: ResponsibleFor.self)
        return responsibleFor(getpid())
    }

    /// Requests microphone and speech-recognition authorization.  Nothing is
    /// asked before the user asks for dictation, and a bundle missing the
    /// matching usage description is never asked at all.
    public static func requestPermissions() async -> PermissionOutcome {
        var micGranted = false
        var speechGranted = false
        let mayPrompt = isOwnResponsibleProcess
        if microphoneUsageDescriptionDeclared {
            micGranted = await requestMicrophoneAccess(mayPrompt: mayPrompt)
        }
        if speechUsageDescriptionDeclared {
            speechGranted = await requestSpeechAccess(mayPrompt: mayPrompt)
        }
        let hasInputDevice = AVCaptureDevice.default(for: .audio) != nil
        let localeSupported = SFSpeechRecognizer(locale: Locale.current) != nil
        return PermissionOutcome(
            micGranted: micGranted,
            speechGranted: speechGranted,
            hasInputDevice: hasInputDevice,
            localeSupported: localeSupported
        )
    }

    private static func requestMicrophoneAccess(mayPrompt: Bool) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            guard mayPrompt else { return false }
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    private static func requestSpeechAccess(mayPrompt: Bool) async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            guard mayPrompt else { return false }
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        @unknown default:
            return false
        }
    }

    /// Opens the input node and starts streaming recognition.  Returns `false`
    /// when the recognizer is unavailable or the input node refuses to start,
    /// which the caller reports as a microphone failure.
    public func start() -> Bool {
        guard recognitionTask == nil else { return true }
        guard let recognizer = SFSpeechRecognizer(locale: Locale.current), recognizer.isAvailable else {
            return false
        }
        self.recognizer = recognizer

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        recognitionRequest = request

        let inputNode = audioEngine.inputNode
        let outputFormat = inputNode.outputFormat(forBus: 0)
        // A device with no input reports a zero sample rate, which the tap
        // rejects outright;  the input format is the usable fallback.
        let format = outputFormat.sampleRate > 0 ? outputFormat : inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0 else { return false }
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }
        isInputTapInstalled = true
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            removeInputTap()
            recognitionRequest = nil
            self.recognizer = nil
            return false
        }

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            guard let self else { return }
            if error != nil {
                // The recognizer gave up:  the microphone is closed and the
                // owner has to leave the recording state.
                self.finishRecognition(.recognitionFailed)
                return
            }
            if let result {
                let text = result.bestTranscription.formattedString
                self.onPartialTranscript(text, 0.5)
                if result.isFinal {
                    // The recognizer finished on its own:  the final
                    // transcript is delivered above, and the session ends.
                    self.finishRecognition(.completed)
                }
            }
        }
        return true
    }

    /// Ends the capture stack once the recognizer is done, and reports why.
    ///
    /// A deliberate `stop()` never reports an ending:  the user asked for
    /// it, so it is not a failure.
    private func finishRecognition(_ end: MacVoiceCaptureEnd) {
        guard claimEnding() else { return }
        stop()
        onRecognitionEnded(end)
    }

    /// Claims the one-shot ending, so the cancellation the ending itself
    /// triggers cannot report a second one.
    private func claimEnding() -> Bool {
        endLock.lock()
        defer { endLock.unlock() }
        if hasEnded { return false }
        hasEnded = true
        return true
    }

    /// Closes the input node and stops recognition.
    public func stop() {
        // A deliberate stop is not an ending the owner has to hear about:
        // claiming it here keeps the cancellation error quiet.
        _ = claimEnding()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        removeInputTap()
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        recognizer = nil
    }

    private func removeInputTap() {
        guard isInputTapInstalled else { return }
        isInputTapInstalled = false
        audioEngine.inputNode.removeTap(onBus: 0)
    }
}
#endif
