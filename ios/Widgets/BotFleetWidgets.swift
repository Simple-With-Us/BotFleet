// The widget extension: the bot's Live Activity, in the Dynamic Island and
// on the Lock Screen. Use a locally prepared still for the chosen avatar.
// When unavailable, draw the bot's state with the built-in mascot.
import ActivityKit
import SwiftUI
import WidgetKit

@main
struct BotFleetWidgets: WidgetBundle {
    var body: some Widget {
        BotActivityWidget()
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
        var components = URLComponents()
        components.scheme = "botfleet"
        components.host = "chat"
        components.queryItems = [
            URLQueryItem(name: "bot", value: context.attributes.botId),
            URLQueryItem(name: "thread", value: context.attributes.threadId),
        ]
        return components.url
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

/// The card's options, as pills — exactly the options the card offered.
private struct AnswerButtons: View {
    let context: ActivityViewContext<BotActivityAttributes>
    let chatURL: URL?

    @ViewBuilder
    var body: some View {
        if context.state.kind == "needsYou",
           let requestId = context.state.requestId, !requestId.isEmpty, !context.state.options.isEmpty {
            if let pairingId = context.attributes.approvalPairingId, !pairingId.isEmpty,
               context.state.options.count <= 3,
               Set(context.state.options).count == context.state.options.count,
               context.state.options.allSatisfy(canAnswerInBackground) {
                ViewThatFits(in: .horizontal) {
                    choices(requestId: requestId, pairingId: pairingId)
                    openForDetails
                }
            } else {
                openForDetails
            }
        }
    }

    // The widget has no CompanionCore dependency. Match the app's permission
    // vocabulary so an unfamiliar verdict never appears as an approval.
    private func canAnswerInBackground(_ option: String) -> Bool {
        let label = option.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, option.utf8.count <= 4096 else { return false }
        guard context.state.isPermission else { return true }
        switch label.lowercased() {
        case "allow", "allow once", "approve", "always allow", "yes", "deny": return true
        default: return false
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

    private func choices(requestId: String, pairingId: String) -> some View {
        HStack(spacing: 8) {
            ForEach(context.state.options, id: \.self) { option in
                let normalized = option.trimmingCharacters(in: .whitespacesAndNewlines)
                let refusal = normalized.caseInsensitiveCompare("Deny") == .orderedSame
                let label = context.state.isPermission && normalized.caseInsensitiveCompare("Always allow") == .orderedSame
                    ? "Allow once" : option
                Button(intent: AnswerApprovalIntent(
                    botId: context.attributes.botId,
                    threadId: context.attributes.threadId,
                    requestId: requestId,
                    choice: option,
                    isPermission: context.state.isPermission,
                    pairingId: pairingId,
                    messageId: context.state.messageId
                )) {
                    Text(verbatim: label)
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
               let still = LiveActivityAvatarCache.image(
                   for: avatar, botId: context.attributes.botId, threadId: context.attributes.threadId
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
