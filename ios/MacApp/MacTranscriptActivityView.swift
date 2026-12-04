import CompanionCore
import SwiftUI

struct MacTranscriptActivityView: View {
    let message: Message
    var isInsideRun = false
    @State private var isExpanded = false

    private var toolName: String {
        message.tool?.name ?? "Activity"
    }

    private var duration: String? {
        guard let milliseconds = message.tool?.durationMs, milliseconds >= 0 else { return nil }
        return Duration.milliseconds(milliseconds)
            .formatted(.units(allowed: [.seconds, .milliseconds], width: .abbreviated))
    }

    private var detail: String? {
        let values = [message.tool?.detail, message.text]
            .compactMap { $0 }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return values.first == values.last ? values.first : values.joined(separator: "\n\n")
    }

    var body: some View {
        Group {
            if message.tool?.target != nil || detail != nil || duration != nil {
                DisclosureGroup(isExpanded: $isExpanded) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let duration {
                            Label(duration, systemImage: "stopwatch")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Duration")
                                .accessibilityValue(duration)
                        }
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
                }
                .disclosureGroupStyle(MacTranscriptDisclosureStyle(
                    expandHelp: "Show activity details",
                    collapseHelp: "Hide activity details"
                ))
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
        }
        .disclosureGroupStyle(MacTranscriptDisclosureStyle(
            expandHelp: "Show individual tool calls",
            collapseHelp: "Hide individual tool calls"
        ))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
        .padding(.leading, 35)
    }
}

private struct MacTranscriptDisclosureStyle: DisclosureGroupStyle {
    var expandHelp: String
    var collapseHelp: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(reduceMotion ? nil : .smooth) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .frame(width: 11)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(configuration.isExpanded ? collapseHelp : expandHelp)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content
                    .padding(.leading, 18)
            }
        }
    }
}
