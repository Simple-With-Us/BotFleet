// The Home Screen chat shortcut and the bot's Live Activity.
import ActivityKit
import Foundation
import SwiftUI
import WidgetKit

@main
struct BotFleetWidgets: WidgetBundle {
    var body: some Widget {
        BotActivityWidget()
        ChatShortcutWidget()
    }
}

private struct ChatShortcutWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "ChatShortcut", provider: ChatShortcutProvider()) { _ in
            ChatShortcutView()
                .widgetURL(URL(string: "botfleet://home-chat"))
        }
        .configurationDisplayName("Chat Shortcut")
        .description("Open the chat you choose in BotFleet.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct ChatShortcutProvider: TimelineProvider {
    struct Entry: TimelineEntry {
        let date: Date
    }

    func placeholder(in context: Context) -> Entry {
        Entry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        completion(placeholder(in: context))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [placeholder(in: context)], policy: .never))
    }
}

private struct ChatShortcutView: View {
    @Environment(\.widgetFamily) private var family
    @Environment(\.colorScheme) private var colorScheme

    private let accent = BotPalette.color("purple")

    var body: some View {
        ViewThatFits(in: .vertical) {
            card(showSetupTip: family == .systemMedium)
            title
                .lineLimit(2)
                .minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .containerBackground(for: .widget) {
            Color(uiColor: .systemBackground)
                .overlay {
                    LinearGradient(
                        colors: [accent.opacity(colorScheme == .dark ? 0.30 : 0.14), .clear],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens your chosen chat in BotFleet")
    }

    private func card(showSetupTip: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "bubble.left.fill")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(colorScheme == .dark ? Color.white : BotPalette.color("black"))
                    .padding(11)
                    .background(accent.opacity(colorScheme == .dark ? 0.35 : 0.17), in: Circle())
                Spacer()
                Image(systemName: "arrow.up.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)

            Spacer(minLength: 6)
            title.fixedSize(horizontal: false, vertical: true)
            if showSetupTip {
                Text("In a chat, tap **+**, then **Use for Widget**.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var title: some View {
        Text("Open Chat")
            .font(.title3.weight(.semibold))
    }
}

struct BotActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: BotActivityAttributes.self) { context in
            LockScreenView(context: context, chatURL: chatURL(context))
                .activityBackgroundTint(.black)
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    OrbitingFace(context: context, size: 40)
                        .padding(.leading, 2)
                }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.headline)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(context.state.line)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.9))
                            .lineLimit(2)
                        if context.state.kind != "needsYou" {
                            Text(timerInterval: context.state.since...context.state.since.addingTimeInterval(86_400), countsDown: false)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.7))
                        }
                    }
                    .padding(.top, 2)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    AnswerButtons(context: context, chatURL: chatURL(context))
                }
            } compactLeading: {
                OrbitingFace(context: context, size: 22)
            } compactTrailing: {
                compactTrailing(context)
            } minimal: {
                OrbitingFace(context: context, size: 20)
            }
            .keylineTint(BotPalette.color(context.state.avatarColor ?? context.attributes.color))
            .widgetURL(chatURL(context))
        }
    }

    private func chatURL(_ context: ActivityViewContext<BotActivityAttributes>) -> URL? {
        guard let stamp = context.attributes.approvalPairingId, stamp.utf8.count <= 256 else { return nil }
        let stampID = stamp.hasPrefix("local:") ? String(stamp.dropFirst("local:".count)) : stamp
        guard [context.attributes.botId, context.attributes.threadId, stampID].allSatisfy(activityRouteID)
        else { return nil }

        var components = URLComponents()
        components.scheme = "botfleet"
        let conversation = [
            URLQueryItem(name: "bot", value: context.attributes.botId),
            URLQueryItem(name: "thread", value: context.attributes.threadId),
            URLQueryItem(name: "pairing", value: stamp),
        ]
        if context.state.kind == "needsYou" {
            guard let request = context.state.requestId, !request.isEmpty, request.utf8.count <= 512,
                  request.utf8.elementsEqual(request.trimmingCharacters(in: .whitespacesAndNewlines).utf8),
                  !request.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return nil }
            let messageID = context.state.messageId
            guard messageID.map(activityRouteID) != false else { return nil }
            components.host = "activity-approval"
            var items = conversation + [
                URLQueryItem(name: "request", value: request),
                URLQueryItem(name: "kind", value: context.state.isPermission ? "approval" : "question"),
            ]
            if let messageID { items.append(URLQueryItem(name: "message", value: messageID)) }
            components.queryItems = items
        } else {
            components.host = "activity-chat"
            components.queryItems = conversation
        }
        return components.url
    }

    private func activityRouteID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    @ViewBuilder
    private func compactTrailing(_ context: ActivityViewContext<BotActivityAttributes>) -> some View {
        switch context.state.kind {
        case "needsYou":
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(BotPalette.color(context.state.avatarColor ?? context.attributes.color))
        case "working":
            Image(systemName: "circle.dotted")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
        case "toReview":
            Circle()
                .fill(BotPalette.color(context.state.avatarColor ?? context.attributes.color))
                .frame(width: 8, height: 8)
        default:
            Circle().fill(BotPalette.color(context.state.avatarColor ?? context.attributes.color)).frame(width: 8, height: 8)
        }
    }
}

private struct LockScreenView: View {
    let context: ActivityViewContext<BotActivityAttributes>
    let chatURL: URL?

    var body: some View {
        VStack(spacing: 10) {
            // Only the summary opens the conversation. The answer controls are
            // sibling App Intent buttons, outside any link or widget-wide URL.
            if let chatURL {
                Link(destination: chatURL) { summary }
                    .accessibilityHint("Open conversation")
            } else {
                summary
            }
            AnswerButtons(context: context, chatURL: chatURL)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private var summary: some View {
        HStack(alignment: .center, spacing: 12) {
            OrbitingFace(context: context, size: 40)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    if context.state.kind == "needsYou" {
                        Image(systemName: "hand.raised.fill")
                            .font(.subheadline.bold())
                            .foregroundStyle(BotPalette.color(context.state.avatarColor ?? context.attributes.color))
                    }
                    Text(context.state.headline)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text(context.state.line)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Preserve the original value of every button sent to the intent. A
/// standing grant must neither masquerade as nor hide a genuine Allow.
private func backgroundChoices(_ options: [String], isPermission: Bool) -> [String] {
    guard !options.isEmpty, options.count <= 3, Set(options).count == options.count else { return [] }
    var supported: [String] = []
    var hasStandingGrant = false
    var approvals = 0
    var denials = 0
    for option in options {
        let label = option.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, option.utf8.count <= 4096 else { return [] }
        if isPermission {
            switch label.lowercased() {
            case "allow", "allow once", "approve", "approve once", "yes": approvals += 1
            case "deny", "deny once", "reject", "reject once", "no": denials += 1
            case "always allow":
                hasStandingGrant = true
                continue
            default: return []
            }
        }
        supported.append(option)
    }
    guard approvals <= 1, denials <= 1, !hasStandingGrant || approvals == 1 else { return [] }
    return supported
}

private struct AnswerButtons: View {
    let context: ActivityViewContext<BotActivityAttributes>
    let chatURL: URL?

    @ViewBuilder
    var body: some View {
        if context.state.kind == "needsYou",
           let requestId = context.state.requestId, !requestId.isEmpty, !context.state.options.isEmpty {
            let options = backgroundChoices(context.state.options, isPermission: context.state.isPermission)
            if let pairingId = context.attributes.approvalPairingId, !pairingId.isEmpty, !options.isEmpty {
                if context.state.isPermission,
                   context.state.line.isEmpty || context.state.line.hasSuffix("…") || context.state.line.utf8.count > 384 {
                    HStack(spacing: 8) {
                        openForDetails
                        if options.contains("Deny") {
                            choices(["Deny"], requestId: requestId, pairingId: pairingId)
                        }
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        choices(options, requestId: requestId, pairingId: pairingId)
                        openForDetails
                    }
                }
            } else {
                openForDetails
            }
        }
    }

    @ViewBuilder private var openForDetails: some View {
        if let chatURL {
            Link("Open to Answer", destination: chatURL)
                .font(.headline)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.white.opacity(0.16), in: Capsule())
        }
    }

    private func choices(_ options: [String], requestId: String, pairingId: String) -> some View {
        HStack(spacing: 8) {
            ForEach(options, id: \.self) { option in
                let normalized = option.trimmingCharacters(in: .whitespacesAndNewlines)
                let refusal = context.state.isPermission
                    && ["deny", "deny once", "reject", "reject once", "no"].contains(normalized.lowercased())
                Button(intent: AnswerApprovalIntent(
                    botId: context.attributes.botId,
                    threadId: context.attributes.threadId,
                    requestId: requestId,
                    choice: option,
                    isPermission: context.state.isPermission,
                    pairingId: pairingId,
                    messageId: context.state.messageId
                )) {
                    Text(verbatim: option)
                        .font(.headline)
                        .foregroundStyle(refusal ? Color.white : BotPalette.contrastingForeground(for: context.state.avatarColor ?? context.attributes.color))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 44)
                        .background(refusal ? Color.white.opacity(0.16) : BotPalette.color(context.state.avatarColor ?? context.attributes.color), in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Send this answer without opening the conversation")
            }
        }
    }
}

/// The face with comets around it and a rainbow ring filling up behind it.
/// The system renders a snapshot, so the comets are a frame — a different
/// one each update — and the ring is a timer-driven `ProgressView`, which is
/// the one kind of motion iOS keeps animating in a Live Activity on its own.
private struct OrbitingFace: View {
    let context: ActivityViewContext<BotActivityAttributes>
    let size: CGFloat

    var body: some View {
        ZStack {
            ProgressView(timerInterval: context.state.since...context.state.since.addingTimeInterval(60), countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                .progressViewStyle(.circular)
                .tint(AngularGradient(colors: [
                    Color(hex: "#A855F7"), Color(hex: "#38BDF8"), Color(hex: "#34D399"),
                    Color(hex: "#FACC15"), Color(hex: "#FB923C"), Color(hex: "#F43F5E"), Color(hex: "#A855F7"),
                ], center: .center))
                .frame(width: size + 4, height: size + 4)
            if let avatar = context.state.avatar,
               avatar.pushedMacApproval != true || !context.isStale,
               let still = LiveActivityAvatarCache.image(
                   for: avatar, botId: context.attributes.botId, threadId: context.attributes.threadId,
                   pushedKey: PushedActivityAvatarKey(
                       pairingID: context.attributes.approvalPairingId, botID: context.attributes.botId,
                       threadID: context.attributes.threadId, requestID: context.state.requestId,
                       messageID: context.state.messageId, isPermission: context.state.isPermission, since: context.state.since
                   )
               ) {
                let image = Image(uiImage: still).resizable()
                switch avatar.crop {
                case .circle:
                    image.scaledToFill().frame(width: size, height: size).clipShape(Circle())
                case .rounded:
                    image.scaledToFill().frame(width: size, height: size)
                        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
                case .square:
                    image.scaledToFill().frame(width: size, height: size).clipped()
                case .fit:
                    image.scaledToFit().frame(width: size, height: size)
                }
            } else {
                BotFaceStill(color: context.state.avatarColor ?? context.attributes.color, state: BotState(rawValue: context.state.face) ?? .idle, size: size, comets: true, at: Date())
            }
        }
        .accessibilityHidden(true)
    }
}
