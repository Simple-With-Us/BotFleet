import SwiftUI
import CompanionCore

/// The Return key control in the Mac Settings window: whether Return sends
/// the message or starts a new line in the composer.
///
/// The raw value is read through `@AppStorage`, so choosing takes effect in
/// the composer at once instead of waiting for the next launch.  The
/// preference is per device, like the chat text size.
struct MacComposerReturnKeySetting: View {
    @AppStorage(ComposerReturnKey.defaultsKey) private var rawValue: String = ComposerReturnKey.defaultValue.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Return Key", selection: $rawValue) {
                ForEach(ComposerReturnKey.allCases, id: \.rawValue) { choice in
                    Text(choice.displayTitle).tag(choice.rawValue)
                }
            }
            Text("Shift+Return always starts a new line.\u{00A0} \u{2318}Return always sends.")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}
