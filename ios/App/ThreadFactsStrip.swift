import SwiftUI
import CompanionCore

/// Compact facts for the conversation on screen, formatted by `ThreadChatFacts`.
struct ThreadFactsStrip: View {
    let facts: ThreadChatFacts.Strip
    #if DEBUG && targetEnvironment(simulator)
    @State private var showDetails = ProcessInfo.processInfo.arguments.contains("-store-preview")
        && ProcessInfo.processInfo.arguments.contains("-preview-chat-details")
    #else
    @State private var showDetails = false
    #endif

    private var detailRows: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(facts.details.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(row.label):")
                        .foregroundStyle(Color.secondary)
                        .layoutPriority(1)
                    Text(row.value)
                        .foregroundStyle(Color.primary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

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
                    ViewThatFits(in: .vertical) {
                        detailRows.fixedSize(horizontal: false, vertical: true)
                        ScrollView { detailRows }
                    }
                    .frame(maxHeight: 180, alignment: .topLeading)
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
