import SwiftUI

/// A compact disclosure for timing and optional usage snapshots saved with a reply.
public struct ReplyTimingView: View {
    public let timing: NativeReplyTiming
    @State private var isPresented = false

    public init(timing: NativeReplyTiming) {
        self.timing = timing
    }

    public var body: some View {
        Button {
            isPresented = true
        } label: {
            Label("Reply Details", systemImage: "clock")
                .padding(.vertical, 4)
                .contentShape(Rectangle())
        }
        .font(.caption)
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        #if os(iOS)
        .sheet(isPresented: $isPresented) {
            NavigationStack {
                ScrollView {
                    details.padding()
                }
                .navigationTitle("Reply Details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { isPresented = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
        #else
        .popover(isPresented: $isPresented) {
            details
                .padding()
                .frame(width: 320, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        #endif
        .accessibilityHint("Shows saved reply timing and provider usage details")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            #if !os(iOS)
            Text("Reply Details")
                .font(.headline)
            #endif

            detailRow("Elapsed", value: "\(timing.elapsedMS) ms")
            if let firstTextMS = timing.firstTextMS {
                detailRow("First Visible Text", value: "\(firstTextMS) ms")
            }
            detailRow("Provider Attempts", value: "\(timing.attempts)")

            if timing.reportedInputTokens != nil || timing.reportedOutputTokens != nil {
                Divider()
                Text("Provider Usage Snapshot")
                    .font(.subheadline.weight(.semibold))
                detailRow("Input Tokens", value: tokenValue(timing.reportedInputTokens))
                detailRow("Output Tokens", value: tokenValue(timing.reportedOutputTokens))
                Text("The provider may include earlier turns in these counts.\u{00A0} Check your provider account for billing.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func detailRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
        .font(.body)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private func tokenValue(_ value: Int?) -> String {
        value.map(String.init) ?? "Unavailable"
    }
}
