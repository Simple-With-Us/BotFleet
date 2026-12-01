import CompanionCore
import SwiftUI

struct MacTranscriptActivityView: View {
    let message: Message
    var isInsideRun = false
    @State private var isExpanded = false

    private var toolName: String {
        message.tool?.name ?? "Activity"
    }

    private var detail: String? {
        let values = [message.tool?.detail, message.text]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return values.first == values.last ? values.first : values.joined(separator: "\n\n")
    }

    var body: some View {
        Group {
            if message.tool?.target != nil || detail != nil {
                DisclosureGroup(isExpanded: $isExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let target = message.tool?.target {
                            Text(verbatim: target)
                                .font(.system(.callout, design: .monospaced))
                        }
                        if let detail {
                            Text(verbatim: detail)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 6)
                    .textSelection(.enabled)
                } label: {
                    header
                        .help(isExpanded ? "Hide activity details" : "Show activity details")
                }
            } else {
                header
            }
        }
        .padding(.horizontal, isInsideRun ? 0 : 10)
        .padding(.vertical, isInsideRun ? 4 : 7)
        .background(
            Color.secondary.opacity(isInsideRun ? 0 : 0.07),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .padding(.leading, isInsideRun ? 0 : 35)
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "wrench.and.screwdriver")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(verbatim: toolName)
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.middle)
            if let sender = message.from?.name, !isInsideRun {
                Text(sender)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            if let tool = message.tool {
                statusLabel(ToolStepStatus(ok: tool.ok))
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    private func statusLabel(_ status: ToolStepStatus) -> some View {
        let symbol: String
        switch status {
        case .done: symbol = "checkmark"
        case .running: symbol = "ellipsis"
        case .failed: symbol = "exclamationmark.circle"
        }
        return Label(status.rawValue, systemImage: symbol)
            .foregroundStyle(status == .failed ? Color.red : Color.secondary)
    }
}

struct MacTranscriptActivityRunView: View {
    let messages: [Message]
    @State private var isExpanded = false

    var body: some View {
        let run = describeActivityRun(messages)
        DisclosureGroup(isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(messages) { message in
                    MacTranscriptActivityView(message: message, isInsideRun: true)
                }
            }
            .padding(.top, 5)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    if let sender = messages.first?.from?.name {
                        Text("\(sender) · \(run.headline)")
                            .fontWeight(.medium)
                            .lineLimit(1)
                    } else {
                        Text(run.headline)
                            .fontWeight(.medium)
                    }
                    Text(run.summary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if run.failedCount > 0 {
                    Label("\(run.failedCount) Failed", systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                }
            }
            .font(.caption)
            .accessibilityElement(children: .combine)
            .help(isExpanded ? "Hide individual tool calls" : "Show individual tool calls")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .padding(.leading, 35)
    }
}
