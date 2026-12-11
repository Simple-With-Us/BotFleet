// The chat text size control in the phone's Settings screen.
//
// The raw value is read through `@AppStorage`, so choosing a size
// re-renders the transcript at once instead of waiting for the next
// launch.  The choice stays on this device:  it never reaches the server,
// because a reading size is not account state.
import SwiftUI
import CompanionCore

struct ChatTextSizeSetting: View {
    @AppStorage(ChatTextSize.defaultsKey) private var rawValue: String = ChatTextSize.defaultValue.rawValue

    var body: some View {
        Picker("Chat Text Size", selection: $rawValue) {
            ForEach(ChatTextSize.allCases, id: \.rawValue) { size in
                Text(size.displayTitle).tag(size.rawValue)
            }
        }
        .accessibilityHint("The size of chat text on this iPhone")
    }
}
