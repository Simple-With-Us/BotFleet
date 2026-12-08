// The model settings of one bot in the native Mac app's editor:  the engine
// and the model it runs on, the effort, the token ceilings, and the fallback
// models it falls over to.
//
// The rules live in CompanionCore,  so this file draws them and does not
// decide them.

import CompanionCore
import SwiftUI

/// The engine, the model and the effort of one selection.
struct MacModelSelectionFields: View {
    @Binding var selection: ModelSelection
    let roster: [Instance]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Engine", selection: $selection.instanceId) {
                ForEach(availableInstances) { instance in
                    Text(instance.settingsDisplayName).tag(instance.instanceId)
                }
            }
            .onChange(of: selection.instanceId) { _, newValue in
                adopt(newValue)
            }
            if let instance = selectedInstance {
                Picker("Model", selection: modelBinding(for: instance)) {
                    ForEach(ModelLineage.latestOptions(for: instance)) { option in
                        Text(option.label).tag("latest:\(option.classKey)")
                    }
                    ForEach(instance.models.options) { option in
                        Text(option.label).tag(option.id)
                    }
                }
                let levels = instance.effortLevels(for: selection.model)
                if !levels.isEmpty {
                    Picker("Reasoning", selection: effortBinding) {
                        Text("Engine Default").tag("")
                        ForEach(levels, id: \.self) { level in
                            Text(level).tag(level)
                        }
                    }
                }
            }
        }
    }

    /// The engines the picker offers.  The one this selection points at
    /// stays even when it is hidden,  so the selection still resolves.
    private var availableInstances: [Instance] {
        roster.listed(keeping: [selection.instanceId])
    }

    private var selectedInstance: Instance? {
        roster.first(where: { $0.instanceId == selection.instanceId })
    }

    /// The model's picker, which carries the model classes as well as the
    /// models themselves.
    private func modelBinding(for instance: Instance) -> Binding<String> {
        Binding(
            get: {
                if let latest = selection.latest, !latest.isEmpty { return "latest:\(latest)" }
                return selection.model
            },
            set: { newTag in
                if newTag.hasPrefix("latest:") {
                    let classKey = String(newTag.dropFirst("latest:".count))
                    selection.latest = classKey
                    if let resolved = ModelLineage.resolveClass(classKey, in: instance) {
                        selection.model = resolved.resolvedId
                    }
                } else {
                    selection.latest = nil
                    selection.model = newTag
                }
                if let effort = selection.effort,
                   !instance.effortLevels(for: selection.model).contains(effort) {
                    selection.effort = nil
                }
            }
        )
    }

    /// The effort picker,  where the engine default is the empty choice.
    private var effortBinding: Binding<String> {
        Binding(
            get: { selection.effort ?? "" },
            set: { newValue in selection.effort = newValue.isEmpty ? nil : newValue }
        )
    }

    /// What a new engine does to the selection:  the model it offers, and
    /// the effort that model takes.
    private func adopt(_ instanceId: String) {
        guard let instance = roster.first(where: { $0.instanceId == instanceId }) else { return }
        if let latest = selection.latest,
           let resolved = ModelLineage.resolveClass(latest, in: instance) {
            selection.model = resolved.resolvedId
        } else {
            selection.latest = nil
            if !instance.models.options.contains(where: { $0.id == selection.model }) {
                selection.model = instance.models.default
            }
        }
        if let effort = selection.effort,
           !instance.effortLevels(for: selection.model).contains(effort) {
            selection.effort = nil
        }
    }
}

/// One token ceiling:  off,  or the number of tokens an entry may use.
struct MacTokenCeilingField: View {
    let title: String
    let help: String
    @Binding var tokens: Int?

    @State private var isOn: Bool
    @State private var value: Int

    init(title: String, help: String, tokens: Binding<Int?>) {
        self.title = title
        self.help = help
        _tokens = tokens
        _isOn = State(initialValue: tokens.wrappedValue != nil)
        _value = State(initialValue: tokens.wrappedValue ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: $isOn) {
                Text(title)
            }
            .onChange(of: isOn) { _, on in
                tokens = on ? max(value, 1) : nil
            }
            if isOn {
                TextField("Tokens", value: $value, format: .number)
                    .textFieldStyle(.roundedBorder)
                    .onChange(of: value) { _, new in
                        tokens = new > 0 ? new : 1
                    }
                Text(help)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
