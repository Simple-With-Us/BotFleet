#if DEBUG
import SwiftUI
import UIKit

/// Launch-scoped diagnostics for the settled chat fixture's real software keyboard.
@MainActor
final class ChatFirstKeystrokeProbe {
    private struct Milestones: Encodable, Sendable {
        var keyboardReady = false
        var inputReceived = false
        var delegateReceived = false
        var bindingObserved = false
        var draftObserved = false
        var mainQueueResponsive = false
        var inputLength = 0
        var delegateLength = 0
        var bindingLength = 0
        var draftLength = 0
        var modelOverwriteCount = 0
        var responderResignCount = 0
    }

    private static var active: ChatFirstKeystrokeProbe?
    private weak var session: Session?
    private let threadID: String
    private let file: URL
    private let writer = DispatchQueue(label: "app.botfleet.chat-first-keystroke-probe")
    private var milestones = Milestones()
    private var observation = 0
    private var observers: [NSObjectProtocol] = []
    private weak var editor: UITextView?
    private weak var marker: UIView?

    static func isRequested(arguments: [String] = ProcessInfo.processInfo.arguments) -> Bool {
        let required = ["-store-preview", "-chat-fixture", "-chat-fixture-settled", "-chat-first-keystroke-probe"]
        return !arguments.contains("-chat-fixture-code") && required.allSatisfy(arguments.contains)
    }

    static func startIfRequested(session: Session, threadID: String, arguments: [String]) -> Bool {
        guard isRequested(arguments: arguments) else { return false }
        if active == nil {
            active = ChatFirstKeystrokeProbe(session: session, threadID: threadID)
        }
        return matching(session: session, threadID: threadID) != nil
    }

    static func matching(session: Session, threadID: String) -> ChatFirstKeystrokeProbe? {
        guard let active, active.session === session, active.threadID == threadID else { return nil }
        return active
    }

    static func matching(editor: UITextView) -> ChatFirstKeystrokeProbe? {
        guard let active, active.editor === editor, active.isFixtureEditor(editor),
              editor.isFirstResponder else { return nil }
        return active
    }

    private init(session: Session, threadID: String) {
        self.session = session
        self.threadID = threadID
        file = URL.documentsDirectory.appending(path: "chat-first-keystroke.json")
        // Clear any previous run before this launch can focus the field.
        Self.write(milestones, to: file)
        listen(to: UITextView.textDidBeginEditingNotification) { probe, event in
            if let field = event.object as? UITextView, probe.isFixtureEditor(field) {
                probe.editor = field
            }
        }
        listen(to: UIResponder.keyboardDidShowNotification) { probe, _ in
            guard let editor = probe.editor, probe.isFixtureEditor(editor), editor.isFirstResponder else { return }
            probe.milestones.keyboardReady = true
            probe.persist()
        }
        listen(to: UITextView.textDidChangeNotification) { probe, event in
            guard let field = event.object as? UITextView, Self.matching(editor: field) === probe else {
                return
            }
            let length = field.text.utf16.count
            probe.milestones.inputLength = length
            probe.milestones.inputReceived = probe.milestones.inputReceived || length > 0
            probe.recordInputObservation()
        }
    }

    private func listen(
        to name: Notification.Name,
        _ action: @escaping @MainActor (ChatFirstKeystrokeProbe, Notification) -> Void
    ) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
            [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                action(self, event)
            }
        })
    }

    private func isFixtureEditor(_ field: UITextView) -> Bool {
        guard let window = marker?.window, window.isKeyWindow else { return false }
        return field.window === window && field.accessibilityIdentifier == "conversation-composer"
    }

    func draftChanged(length: Int) {
        guard marker?.window?.isKeyWindow == true else { return }
        milestones.draftLength = length
        milestones.draftObserved = milestones.draftObserved || length > 0
        recordInputObservation()
    }

    func delegateChanged(length: Int) {
        milestones.delegateReceived = milestones.delegateReceived || length > 0
        milestones.delegateLength = length
        persist()
    }

    func bindingReadBack(length: Int, matchesEditor: Bool) {
        milestones.bindingObserved = milestones.bindingObserved || (matchesEditor && length > 0)
        milestones.bindingLength = length
        persist()
    }

    func willReplaceEditorText() {
        guard milestones.inputReceived || milestones.delegateReceived else { return }
        milestones.modelOverwriteCount += 1
        persist()
    }

    func willResignResponder() {
        guard milestones.inputReceived || milestones.delegateReceived else { return }
        milestones.responderResignCount += 1
        persist()
    }

    private func recordInputObservation() {
        observation += 1
        let current = observation
        milestones.mainQueueResponsive = false
        persist()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.observation == current else { return }
            self.milestones.mainQueueResponsive = true
            self.persist()
        }
    }

    private func persist() {
        let snapshot = milestones
        let destination = file
        writer.async { Self.write(snapshot, to: destination) }
    }

    private nonisolated static func write(_ milestones: Milestones, to url: URL) {
        guard let data = try? JSONEncoder().encode(milestones) else { return }
        try? data.write(to: url, options: .atomic)
    }

    struct WindowMarker: UIViewRepresentable {
        let probe: ChatFirstKeystrokeProbe

        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            view.isUserInteractionEnabled = false
            probe.marker = view
            return view
        }

        func updateUIView(_ uiView: UIView, context: Context) {}
    }
}
#endif
