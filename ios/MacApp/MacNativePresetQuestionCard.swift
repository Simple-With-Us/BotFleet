import CompanionCore
import SwiftUI

struct MacNativePresetQuestionCard: View {
    let question: NativeCodexPresetQuestion
    var answer: (String) async -> Bool
    @State private var submitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: question.title.isEmpty ? "Choose an Option" : question.title)
                .font(.headline)
                .lineLimit(2)
                .accessibilityAddTraits(.isHeader)

            ViewThatFits(in: .vertical) {
                prompt.fixedSize(horizontal: false, vertical: true)
                ScrollView { prompt }
                    .scrollIndicators(.visible)
            }
            .frame(maxHeight: 62)

            ViewThatFits(in: .vertical) {
                options.fixedSize(horizontal: false, vertical: true)
                ScrollView { options }
                    .scrollIndicators(.visible)
            }
            .frame(maxHeight: 136)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.quaternary.opacity(0.25))
    }

    private var prompt: some View {
        Text(verbatim: question.prompt)
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(question.choices.indices, id: \.self) { index in
                let choice = question.choices[index]
                Button {
                    submitting = true
                    Task {
                        if !(await answer(choice.label)) { submitting = false }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: choice.label)
                            .lineLimit(nil)
                            .fixedSize(horizontal: false, vertical: true)
                        if !choice.detail.isEmpty {
                            Text(verbatim: choice.detail)
                                .font(.caption)
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(submitting)
                .help("Send this choice to Codex")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
