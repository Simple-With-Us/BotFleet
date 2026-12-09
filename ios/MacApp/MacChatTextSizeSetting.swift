import SwiftUI
import CompanionCore

/// The chat text size control in the Mac Settings window.
///
/// The raw value is read through `@AppStorage`, so choosing a size re-renders
/// the transcript at once instead of waiting for the next launch.
struct MacChatTextSizeSetting: View {
    @AppStorage(ChatTextSize.defaultsKey) private var rawValue: String = ChatTextSize.defaultValue.rawValue

    var body: some View {
        Picker("Chat Text Size", selection: $rawValue) {
            ForEach(ChatTextSize.allCases, id: \.rawValue) { size in
                Text(size.displayTitle).tag(size.rawValue)
            }
        }
        .help("The size of chat transcript text on this Mac")
    }
}
