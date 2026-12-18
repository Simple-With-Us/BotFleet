import SwiftUI

/// The same reported allowance and reset time on the phone and the Mac.
public struct PlanAllowanceRow: View {
    private let window: QuotaWindow
    private let nowMs: Double

    public init(window: QuotaWindow, nowMs: Double) {
        self.window = window
        self.nowMs = nowMs
    }

    public var body: some View {
        let localReset = QuotaDisplay.resetDateText(window)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: QuotaDisplay.allowanceLabel(window)).fixedSize()
                Spacer(minLength: 0)
                details(localReset, alignment: .trailing).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: QuotaDisplay.allowanceLabel(window))
                details(localReset, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }

    private func details(_ localReset: String?, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            Text(QuotaDisplay.allowanceText(window))
                .monospacedDigit()
                .foregroundStyle(window.isExhausted == true ? Color.orange : Color.primary)
            Text(QuotaDisplay.resetText(window, nowMs: nowMs))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let localReset {
                Text(localReset)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
