import SwiftUI
import CompanionCore

/// Compact facts for the conversation on screen. Shared by the iPhone chat
/// and the Mac window. Figures come from `ThreadChatFacts`; this view does
/// not invent any.
struct ThreadFactsStrip: View {
    let facts: ThreadChatFacts.Strip
    @State private var showDetails = false

    var body: some View {
        if facts.hasContent {
            VStack(alignment: .leading, spacing: 3) {
                if facts.headline != nil || !facts.details.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        if let headline = facts.headline {
                            Text(headline)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        if !facts.details.isEmpty {
                            Button {
                                showDetails.toggle()
                            } label: {
                                HStack(spacing: 4) {
                                    Text("Details")
                                    Image(systemName: showDetails ? "chevron.down" : "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                }
                                .foregroundStyle(Color.secondary)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(showDetails ? "Hide Details" : "Show Details")
                        }
                    }
                }
                if let summary = facts.summaryLine {
                    Text(summary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if showDetails && !facts.details.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(facts.details.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .firstTextBaseline) {
                                Text("\(row.label):")
                                    .foregroundStyle(Color.secondary)
                                Spacer(minLength: 8)
                                Text(row.value)
                                    .foregroundStyle(Color.primary)
                                    .monospacedDigit()
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .font(.caption)
            .foregroundStyle(Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }
}
