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

    var body: some View {
        Group {
            if usesTVFace {
                MacTVFaceAvatar(
                    color: bot.color,
                    state: expression.rawValue,
                    size: size,
                    animated: animated,
                    fallbackSymbol: expression.symbolName,
                    companionBase: companionBase
                )
            } else {
                Image(systemName: expression.symbolName)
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
        .help(expression.displayLabel)
        .accessibilityHidden(true)
    }
}
