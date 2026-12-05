import SwiftUI
import CompanionCore

/// Compact facts for the conversation on screen. Shared by the iPhone chat
/// and the Mac window. Figures come from `ThreadChatFacts`; this view does
/// not invent any.
struct ThreadFactsStrip: View {
    let facts: ThreadChatFacts.Strip

    var body: some View {
        if facts.hasContent {
            VStack(alignment: .leading, spacing: 2) {
                if let headline = facts.headline {
                    Text(headline)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.primary)
                }
                if let context = facts.context {
                    Text(context)
                }
                if let session = facts.sessionLine {
                    Text(session)
                }
                if let note = facts.timingNote {
                    Text(note)
                }
                if let tokens = facts.tokenLine {
                    Text(tokens)
                }
                if !facts.details.isEmpty {
                    DisclosureGroup("Details") {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(facts.details.enumerated()), id: \.offset) { _, row in
                                HStack(alignment: .firstTextBaseline) {
                                    Text(row.label)
                                    Spacer(minLength: 8)
                                    Text(row.value)
                                        .monospacedDigit()
                                }
                            }
                        }
                        .padding(.top, 2)
                    }
                }
            }
            .font(.caption)
            .foregroundStyle(Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(facts.accessibilityLabel)
        }
    }
}
