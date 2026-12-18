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
        let allowance = QuotaDisplay.allowanceDetails(window, nowMs: nowMs)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(verbatim: QuotaDisplay.allowanceLabel(window)).fixedSize()
                Spacer(minLength: 0)
                details(allowance, alignment: .trailing).fixedSize()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: QuotaDisplay.allowanceLabel(window))
                details(allowance, alignment: .leading)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }

    private func details(_ allowance: QuotaDisplay.AllowanceDetails, alignment: HorizontalAlignment) -> some View {
        VStack(alignment: alignment, spacing: 2) {
            if let usage = allowance.usage {
                Text(usage)
                    .monospacedDigit()
                    .foregroundStyle(allowance.isExhausted ? Color.orange : Color.primary)
            }
            Text(allowance.reset)
                .font(.caption)
                .foregroundStyle(.secondary)
            if let localReset = allowance.localReset {
                Text(localReset)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
