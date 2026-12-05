import SwiftUI
import UIKit
import CompanionCore

/// Multi-line composer field with a keyboard `inputAccessoryView` Hide control.
/// Grows from one line up to the 8-line cap instead of scrolling internally,
/// matching the TextField with `lineLimit(1...8)` it replaced.
struct ComposerMultilineField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var placeholder: String
    var isEditable: Bool
    var usesKeyboardAccessory: Bool
    var onHideKeyboard: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            text: $text,
            isFocused: $isFocused,
            onHideKeyboard: onHideKeyboard
        )
    }

    func makeUIView(context: Context) -> UITextView {
        let view = ComposerTextView()
        view.backgroundColor = .clear
        view.font = UIFont.preferredFont(forTextStyle: .body)
        view.textContainerInset = UIEdgeInsets(top: 11, left: 10, bottom: 11, right: 10)
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        // The viewport grows to eight lines, but TextKit must lay out the
        // whole draft so overflow can actually scroll rather than truncate.
        view.textContainer.maximumNumberOfLines = 0
        view.delegate = context.coordinator
        view.accessibilityIdentifier = "conversation-composer"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        context.coordinator.textView = view
        context.coordinator.applyAccessory(to: view, enabled: usesKeyboardAccessory)
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let view = uiView as? ComposerTextView,
              let width = proposal.width, width > 0 else { return nil }
        let naturalHeight = view.fittedHeight(width: width)
        return CGSize(width: width, height: min(naturalHeight, proposal.height ?? naturalHeight))
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        context.coordinator.text = $text
        context.coordinator.isFocused = $isFocused
        context.coordinator.onHideKeyboard = onHideKeyboard
        let accessoryChanged = context.coordinator.applyAccessory(to: uiView, enabled: usesKeyboardAccessory)
        if uiView.text != text {
#if DEBUG
            ChatFirstKeystrokeProbe.matching(editor: uiView)?.willReplaceEditorText()
#endif
            let selectedRange = uiView.selectedRange
            let contentOffset = uiView.contentOffset
            uiView.text = text
            // Reassigning text discards the selection and the scroll position,
            // so restore both (clamped to the new length) to keep the cursor
            // where the user left it during programmatic draft edits.
            let length = (text as NSString).length
            let location = min(selectedRange.location, length)
            let rangeLength = min(selectedRange.length, length - location)
            uiView.selectedRange = NSRange(location: location, length: rangeLength)
            if uiView.isScrollEnabled, uiView.contentOffset != contentOffset {
                uiView.setContentOffset(contentOffset, animated: false)
            }
            (uiView as? ComposerTextView)?.draftDidChange()
        }
        if uiView.isEditable != isEditable { uiView.isEditable = isEditable }
        if uiView.isSelectable != isEditable { uiView.isSelectable = isEditable }
        // Announce the placeholder only while the draft is empty; once there is
        // typed content, a nil label lets VoiceOver read the text itself.
        let accessibilityLabel = text.isEmpty ? placeholder : nil
        if uiView.accessibilityLabel != accessibilityLabel { uiView.accessibilityLabel = accessibilityLabel }
        // Reconcile first-responder state unconditionally: when editing is
        // disabled (dictation hand-off), a lingering first responder would
        // leave a stale isFocused binding behind.
        if isFocused, isEditable, !uiView.isFirstResponder {
            uiView.becomeFirstResponder()
        } else if !isFocused || !isEditable, uiView.isFirstResponder {
#if DEBUG
            ChatFirstKeystrokeProbe.matching(editor: uiView)?.willResignResponder()
#endif
            uiView.resignFirstResponder()
        }
        if accessoryChanged, uiView.isFirstResponder {
            // Assigning inputAccessoryView does not refresh a visible keyboard;
            // reload so the Hide bar appears or disappears immediately.
            uiView.reloadInputViews()
        }
    }
}

/// UITextView whose intrinsic height grows with the draft, capped at the
/// 8-line maximum so a long draft expands the composer instead of scrolling
/// inside a one-line strip.
private final class ComposerTextView: UITextView {
    private struct SizeRequest: Equatable {
        let text: String
        let width: CGFloat
        let font: UIFont
        let insets: UIEdgeInsets
    }

    private struct DraftSize {
        let height: CGFloat
        let overflows: Bool
    }

    private static let visibleLineLimit = 8

    // SwiftUI asks for sizes at proposed widths during layout. The detached
    // text view measures those proposals without changing the active keyboard
    // field's viewport, selection, or input configuration.
    private lazy var sizingView: UITextView = {
        let view = UITextView()
        view.isScrollEnabled = false
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.maximumNumberOfLines = Self.visibleLineLimit + 1
        return view
    }()
    private var recentSizes: [(request: SizeRequest, size: DraftSize)] = []
    private var cachedHeightLimit: (font: UIFont, insets: UIEdgeInsets, height: CGFloat)?

    private var lastLayoutSize: CGSize = .zero
    private var lastLayoutSelection: NSRange?
    private var lastLayoutText: String?

    override func layoutSubviews() {
        let oldSize = lastLayoutSize
        let resized = oldSize != bounds.size
        let caretWasVisible: Bool
        if resized, isScrollEnabled, let selection = selectedTextRange {
            caretWasVisible = CGRect(origin: contentOffset, size: oldSize).contains(caretRect(for: selection.start))
        } else {
            caretWasVisible = false
        }
        let selectionChanged = lastLayoutSelection != selectedRange
        let textChanged = lastLayoutText != text
        super.layoutSubviews()

        lastLayoutSize = bounds.size
        lastLayoutSelection = selectedRange
        lastLayoutText = text
        guard bounds.width > 0, bounds.height > 0 else { return }
        let size = draftSize(at: bounds.width)
        let shouldScroll = size.overflows || size.height > bounds.height + 1
        let scrollModeChanged = isScrollEnabled != shouldScroll
        if scrollModeChanged {
            isScrollEnabled = shouldScroll
            if !shouldScroll, contentOffset != .zero { setContentOffset(.zero, animated: false) }
        }
        // Offset-only layouts include the person's deliberate scroll gesture.
        // Follow edits/selection movement, or a resize that hid a caret that
        // was visible before it, never an unchanged offscreen selection.
        if scrollModeChanged || selectionChanged || textChanged || caretWasVisible {
            ensureSelectionVisible()
        }
    }

    func draftDidChange() {
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func draftSize(at width: CGFloat) -> DraftSize {
        guard width > 0, let font else { return DraftSize(height: 44, overflows: false) }
        let request = SizeRequest(text: text ?? "", width: width, font: font, insets: textContainerInset)
        if let cached = recentSizes.first(where: { $0.request == request }) { return cached.size }

        let verticalInsets = request.insets.top + request.insets.bottom
        let minimum = ceil(font.lineHeight + verticalInsets)
        let maximum = maximumDraftHeight
        let measuredText = request.text.last?.isNewline == true ? request.text + "\u{200B}" : request.text
        if sizingView.text != measuredText { sizingView.text = measuredText }
        let measured = ceil(sizingView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height)
        let size = DraftSize(height: min(max(measured, minimum), maximum), overflows: measured > maximum)
        if recentSizes.count == 2 { recentSizes.removeFirst() }
        recentSizes.append((request, size))
        return size
    }

    var maximumDraftHeight: CGFloat {
        guard let font else { return 44 }
        let insets = textContainerInset
        if let cachedHeightLimit, cachedHeightLimit.font == font, cachedHeightLimit.insets == insets {
            return cachedHeightLimit.height
        }
        // TextKit rounds the height of each line independently. Measure the
        // eight-line cap with the same font and insets used for drafts.
        sizingView.font = font
        sizingView.textContainerInset = insets
        sizingView.text = String(repeating: "M\n", count: Self.visibleLineLimit - 1) + "M"
        let proposal = CGSize(width: 320, height: CGFloat.greatestFiniteMagnitude)
        let limit = ceil(sizingView.sizeThatFits(proposal).height)
        cachedHeightLimit = (font, insets, limit)
        return limit
    }

    func ensureSelectionVisible() {
        guard isScrollEnabled, let selectedTextRange else { return }
        let selectionRect = selectedTextRange.isEmpty
            ? caretRect(for: selectedTextRange.start)
            : firstRect(for: selectedTextRange)
        let visibleRect = CGRect(origin: contentOffset, size: bounds.size)
        guard bounds.width > 0, bounds.height > 0, !visibleRect.contains(selectionRect) else { return }
        // Use actual laid-out geometry, independent of responder/animation
        // state, and only change axes where the selection is out of view.
        var desired = contentOffset
        if selectionRect.minY < visibleRect.minY {
            desired.y = selectionRect.minY - textContainerInset.top
        } else if selectionRect.maxY > visibleRect.maxY {
            desired.y = selectionRect.maxY + textContainerInset.bottom - bounds.height
        }
        if selectionRect.minX < visibleRect.minX {
            desired.x = selectionRect.minX - textContainerInset.left
        } else if selectionRect.maxX > visibleRect.maxX {
            desired.x = selectionRect.maxX + textContainerInset.right - bounds.width
        }
        let maxY = max(0, contentSize.height - bounds.height)
        let maxX = max(0, contentSize.width - bounds.width)
        desired = CGPoint(x: min(max(0, desired.x), maxX), y: min(max(0, desired.y), maxY))
        if desired != contentOffset { setContentOffset(desired, animated: false) }
    }

    func fittedHeight(width: CGFloat) -> CGFloat {
        draftSize(at: width).height
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: fittedHeight(width: bounds.width))
    }
}

final class Coordinator: NSObject, UITextViewDelegate {
    var text: Binding<String>
    var isFocused: Binding<Bool>
    var onHideKeyboard: () -> Void
    weak var textView: UITextView?
    private var accessoryView: ComposerKeyboardAccessoryView?

    init(text: Binding<String>, isFocused: Binding<Bool>, onHideKeyboard: @escaping () -> Void) {
        self.text = text
        self.isFocused = isFocused
        self.onHideKeyboard = onHideKeyboard
    }

    @discardableResult
    func applyAccessory(to textView: UITextView, enabled: Bool) -> Bool {
        if enabled, accessoryView == nil {
            let bar = ComposerKeyboardAccessoryView()
            bar.onHide = { [weak self] in
                guard let self else { return }
                self.isFocused.wrappedValue = false
                self.textView?.resignFirstResponder()
                self.onHideKeyboard()
            }
            accessoryView = bar
        }
        let desired = enabled ? accessoryView : nil
        guard textView.inputAccessoryView !== desired else { return false }
        textView.inputAccessoryView = desired
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        let value = textView.text ?? ""
#if DEBUG
        let probe = ChatFirstKeystrokeProbe.matching(editor: textView)
        probe?.delegateChanged(length: value.utf16.count)
#endif
        if text.wrappedValue != value {
            text.wrappedValue = value
        }
#if DEBUG
        if let probe {
            let boundDraft = text.wrappedValue
            probe.bindingReadBack(length: boundDraft.utf16.count, matchesEditor: boundDraft == value)
        }
#endif
        (textView as? ComposerTextView)?.draftDidChange()
    }

    func textViewDidBeginEditing(_ textView: UITextView) {
        if !isFocused.wrappedValue {
            isFocused.wrappedValue = true
        }
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        if isFocused.wrappedValue {
            isFocused.wrappedValue = false
        }
    }
}

// MARK: - Keyboard accessory

private final class ComposerKeyboardAccessoryView: UIView {
    var onHide: (() -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = .flexibleHeight
        backgroundColor = UIColor.secondarySystemGroupedBackground

        let hide = UIButton(type: .system)
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: ComposerInputChrome.hideKeyboardSymbolName)
        config.title = ComposerInputChrome.hideKeyboardTitle
        config.imagePadding = 4
        config.imagePlacement = .leading
        config.baseForegroundColor = UIColor.secondaryLabel
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.preferredFont(forTextStyle: .subheadline)
            return out
        }
        hide.configuration = config
        hide.addAction(UIAction { [weak self] _ in
            self?.onHide?()
        }, for: .touchUpInside)
        hide.accessibilityLabel = ComposerInputChrome.hideKeyboardTitle

        addSubview(hide)
        hide.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 44),
            hide.centerXAnchor.constraint(equalTo: centerXAnchor),
            hide.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }
}

#if DEBUG
/// Synthetic simulator-only regression surface, embedded in the existing CI
/// preview. It uses the real representable, coordinator and text view.
struct ComposerScrollRegressionPreview: View {
    @State private var draft = ""
    @State private var focused = false
    @State private var fieldWidth: CGFloat = 320
    @State private var fieldHeight: CGFloat?
    @State private var summary = "Composer regression running"

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(summary).font(.caption)
            ComposerMultilineField(
                text: $draft, isFocused: $focused, placeholder: "Synthetic draft",
                isEditable: true, usesKeyboardAccessory: false, onHideKeyboard: {}
            )
            .frame(width: fieldWidth, height: fieldHeight)
            .frame(minHeight: 44)
            .border(.secondary)
        }
        .task { await exerciseComposer() }
    }

    @MainActor
    private func exerciseComposer() async {
        var checks: [String: Bool] = [:]
        var detailChecks: [String: Bool] = [:]
        var captures: [(String, UIImage)] = []
        func settle() async {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        func find(_ root: UIView) -> ComposerTextView? {
            if let field = root as? ComposerTextView { return field }
            for child in root.subviews {
                if let field = find(child) { return field }
            }
            return nil
        }
        await settle()
        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
        guard let field = windows.compactMap({ find($0) }).first else {
            writeResult(["real composer located": false], captures: [])
            summary = "FAIL: composer absent"
            return
        }
        func capture(_ title: String) {
            field.layoutIfNeeded()
            let image = UIGraphicsImageRenderer(bounds: field.bounds).image { _ in
                field.drawHierarchy(in: field.bounds, afterScreenUpdates: true)
            }
            captures.append((title, image))
        }
        checks["initial short draft does not scroll"] = !field.isScrollEnabled
        field.insertText("a")
        field.delegate?.textViewDidChange?(field)
        detailChecks["first typed character reaches the draft"] = field.text == "a" && draft == "a"
        field.deleteBackward()
        field.delegate?.textViewDidChange?(field)
        detailChecks["deleting the first character clears the draft"] = field.text.isEmpty && draft.isEmpty
        // UIKit input plus the real coordinator path, before SwiftUI's binding
        // update. This reproduces the equality-guard bug rather than assigning
        // only the SwiftUI draft programmatically.
        field.insertText((1...14).map { "Typed synthetic line \($0)" }.joined(separator: "\n"))
        field.delegate?.textViewDidChange?(field)
        await settle()
        checks["typed growth enables scrolling"] = field.isScrollEnabled
        let cap = field.maximumDraftHeight
        checks["typed growth viewport is capped at eight lines"] = field.bounds.height <= cap + 1 && field.bounds.height >= cap - 1
        checks["typed input reached the binding"] = draft == field.text
        capture("Typed growth: fourteen lines, scrolling enabled")
        field.selectedRange = NSRange(location: 0, length: (field.text as NSString).length)
        field.deleteBackward()
        field.insertText("Short typed draft")
        field.delegate?.textViewDidChange?(field)
        await settle()
        checks["typed shrink disables scrolling"] = !field.isScrollEnabled
        capture("Typed shrink: one line, scrolling disabled")
        draft = String(repeating: "wrap ", count: 16)
        fieldWidth = 80
        await settle()
        checks["narrow width enables overflow scrolling"] = field.isScrollEnabled
        fieldWidth = 320
        await settle()
        checks["wider width disables overflow scrolling"] = !field.isScrollEnabled
        let wideOffset = field.contentOffset
        _ = field.fittedHeight(width: 80)
        detailChecks["proposed width cannot change the live scroll mode"] = !field.isScrollEnabled
        detailChecks["proposed width cannot move the live viewport"] = field.contentOffset == wideOffset
        capture("Resize: same draft at wider width, scrolling disabled")
        draft = (1...20).map { "Programmatic synthetic line \($0)" }.joined(separator: "\n")
        await settle()
        field.selectedRange = NSRange(location: (field.text as NSString).length, length: 0)
        field.contentOffset = .zero
        draft = (1...12).map { "Shortened synthetic line \($0)" }.joined(separator: "\n")
        await settle()
        let expectedEnd = (field.text as NSString).length
        checks["programmatic edit clamps the selection"] = field.selectedRange.location == expectedEnd
        if let selection = field.selectedTextRange {
            let caret = field.caretRect(for: selection.start)
            checks["programmatic cursor remains visible"] = CGRect(origin: field.contentOffset, size: field.bounds.size).contains(caret)
        } else {
            checks["programmatic cursor remains visible"] = false
        }
        capture("Programmatic shortening: twelve lines, end selection")
        field.insertText("\nAnother typed line while scrolling")
        field.delegate?.textViewDidChange?(field)
        await settle()
        checks["editing while scrolling preserves capped height"] = field.isScrollEnabled && abs(field.bounds.height - cap) <= 1
        fieldHeight = 70
        await settle()
        checks["height-only resize uses the smaller viewport"] = abs(field.bounds.height - 70) <= 1
        if let selection = field.selectedTextRange {
            checks["height-only resize keeps the cursor visible"] = CGRect(origin: field.contentOffset, size: field.bounds.size).contains(field.caretRect(for: selection.start))
        } else {
            checks["height-only resize keeps the cursor visible"] = false
        }
        capture("Height-only resize: seventy-point viewport, end selection")
        field.contentOffset = .zero
        let readingOffset = field.contentOffset
        field.setNeedsLayout()
        field.layoutIfNeeded()
        await settle()
        checks["unchanged layout preserves intentional reading offset"] = abs(field.contentOffset.y - readingOffset.y) <= 1
        field.contentOffset = CGPoint(x: 30, y: field.contentOffset.y)
        field.ensureSelectionVisible()
        await settle()
        if let selection = field.selectedTextRange {
            checks["horizontal drift recovers visible cursor"] = CGRect(origin: field.contentOffset, size: field.bounds.size).contains(field.caretRect(for: selection.start))
        } else {
            checks["horizontal drift recovers visible cursor"] = false
        }
        fieldHeight = nil
        draft = (1...8).map { "Boundary line \($0)" }.joined(separator: "\n")
        await settle()
        detailChecks["eight lines fit without scrolling"] = !field.isScrollEnabled
        draft += "\n"
        await settle()
        detailChecks["empty ninth line enables scrolling"] = field.isScrollEnabled
        draft = (1...5).map { "Constrained line \($0)" }.joined(separator: "\n")
        fieldHeight = 70
        await settle()
        detailChecks["constrained viewport scrolls even below eight lines"] = field.isScrollEnabled
        let passed = writeResult(checks, detailChecks: detailChecks, captures: captures)
        summary = passed ? "PASS: composer regression" : "FAIL: composer regression"
    }

    @discardableResult
    private func writeResult(
        _ checks: [String: Bool], detailChecks: [String: Bool] = [:], captures: [(String, UIImage)]
    ) -> Bool {
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return false }
        let passed = !checks.isEmpty && checks.values.allSatisfy { $0 } && detailChecks.values.allSatisfy { $0 }
        let width: CGFloat = 360
        let height = captures.reduce(CGFloat(70)) { $0 + 36 + $1.1.size.height * 336 / max($1.1.size.width, 1) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height)).image { context in
            UIColor.systemBackground.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let title = passed ? "PASS: real composer regression" : "FAIL: real composer regression"
            (title as NSString).draw(at: CGPoint(x: 12, y: 12), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 16), .foregroundColor: passed ? UIColor.systemGreen : UIColor.systemRed])
            var y: CGFloat = 60
            for (label, snapshot) in captures {
                (label as NSString).draw(in: CGRect(x: 12, y: y, width: 336, height: 30), withAttributes: [.font: UIFont.systemFont(ofSize: 11), .foregroundColor: UIColor.label])
                y += 36
                let h = snapshot.size.height * 336 / max(snapshot.size.width, 1)
                snapshot.draw(in: CGRect(x: 12, y: y, width: 336, height: h))
                y += h
            }
        }
        do {
            try image.pngData()?.write(to: directory.appendingPathComponent("composer-regression.png"), options: .atomic)
            let report = try JSONSerialization.data(withJSONObject: [
                "checks": checks,
                "detailChecks": detailChecks,
                "passed": passed,
            ], options: [.sortedKeys])
            try report.write(to: directory.appendingPathComponent("composer-regression.json"), options: .atomic)
            return passed
        } catch {
            return false
        }
    }
}
#endif
