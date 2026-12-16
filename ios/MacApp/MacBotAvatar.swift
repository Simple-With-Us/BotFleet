// Situation-driven bot identity for BotFleetMac.
//
// TV-Face crop plays the one-file WebP pack (same art as web/iOS).  Other crops
// keep the lightweight SF Symbol mascot so the sidebar stays cheap.  Pack load
// failures inside MacTVFaceAvatar fall back to the same symbol.

import SwiftUI
import CompanionCore

struct MacBotAvatar: View {
    let bot: Bot
    let expression: MacMascotExpression
    var size: CGFloat = 28
    var animated: Bool = true
    @EnvironmentObject private var session: MacSession

    private var usesTVFace: Bool {
        bot.avatarCrop == .tvface
    }

    private var companionBase: URL? {
        TVFaceOneFilePacks.companionBase(host: session.host, port: session.port)
    }

    /// The coarse expression from the row, upgraded when the visible transcript
    /// has a tool still running. The chat views keep passing the coarse face,
    /// so this is the only place the Mac avatar learns the tool.
    private var drawnExpression: MacMascotExpression {
        if expression == .sleeping || expression == .poweringDown {
            return expression
        }
        let last = session.state.visibleTranscript(
            forThread: bot.threadId,
            activeLeafId: bot.activeLeafId
        ).last
        if let name = ActivityFace.liveStateName(
            kind: last?.kind.rawValue ?? "",
            toolName: last?.tool?.name,
            ok: last?.tool?.ok
        ), let live = MacMascotExpression(rawValue: name) {
            return live
        }
        return expression
    }

    var body: some View {
        Group {
            if usesTVFace {
                MacTVFaceAvatar(
                    color: bot.color,
                    state: drawnExpression.rawValue,
                    size: size,
                    animated: animated,
                    fallbackSymbol: drawnExpression.symbolName,
                    companionBase: companionBase
                )
            } else {
                Image(systemName: drawnExpression.symbolName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: max(12, size - 4), height: max(12, size - 4))
                    .foregroundColor(.accentColor)
                    .padding(4)
                    .frame(width: size, height: size)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            }
        }
        .frame(width: size, height: size)
        .help(drawnExpression.displayLabel)
        .accessibilityHidden(true)
    }
}
