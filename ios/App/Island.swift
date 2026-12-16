import SwiftUI
import CompanionCore

/// The roster's in-app approval panel. The system Dynamic Island and its
/// Live Activity keep their own presentations.
struct NeedsYouIsland: View {
    private struct Approval {
        struct ID: Hashable {
            let pairingID: String?
            let threadID: String
            let messageID: String
            let requestID: String
        }

        struct Avatar: Hashable {
            let url: String?
            let crop: AvatarCrop?
        }

        let id: ID
        let chat: Chat
        let card: OptionCard

        var avatar: Avatar {
            switch chat {
            case let .bot(bot): Avatar(url: bot.avatarUrl, crop: bot.avatarCrop)
            case let .room(room): Avatar(url: room.avatarUrl, crop: room.avatarCrop)
            }
        }

        var question: String {
            card.subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? card.title
                : card.subtitle
        }
    }

    let update: ChatUpdate?
    let open: (Chat) -> Void
    @EnvironmentObject private var session: Session
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dismissed = Set<Approval.ID>()
    @State private var answering = Set<Approval.ID>()
    @State private var attentionLive = true

    private var approval: Approval? {
#if DEBUG
        // The roster remains mounted beside the chat on iPad. Keep its tap
        // dismissal layer out of the software keyboard fixture.
        guard !ChatFirstKeystrokeProbe.isRequested() else { return nil }
#endif
        // Two branches can offer identical questions. Revalidate the exact
        // message that produced this panel before displaying or answering it.
        guard let update, update.kind == .needsYou, let expected = update.pendingApproval,
              let pending = session.state.pendingApproval(matching: expected, in: update.chat),
              let chat = session.state.chat(forThread: pending.threadID) else { return nil }
        let id = Approval.ID(
            pairingID: session.transcriptPairingID,
            threadID: pending.threadID,
            messageID: pending.messageID,
            requestID: pending.requestID
        )
        guard !dismissed.contains(id) else { return nil }
        return Approval(id: id, chat: chat, card: pending.card)
    }

    var body: some View {
        let presented = approval
        let expanded = presented != nil
        GeometryReader { area in
            ZStack(alignment: .top) {
                if let presented {
                    Color.black.opacity(0.001)
                        .ignoresSafeArea()
                        .onTapGesture { dismissed.insert(presented.id) }
                        .accessibilityHidden(true)

                    panel(
                        for: presented,
                        width: max(0, min(area.size.width - 24, dynamicTypeSize.isAccessibilitySize ? 380 : 288)),
                        height: max(0, area.size.height - 16)
                    )
                    .id(presented.id)
                    .padding(.top, 8)
                    .transition(.opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.6, anchor: .top)))
                    .task(id: presented.id) {
                        attentionLive = true
                        do {
                            try await Task.sleep(for: .seconds(30))
                            attentionLive = false
                        } catch {
                            // A replacement approval owns its own attention window.
                        }
                    }
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.55, dampingFraction: 0.78), value: expanded)
        .preference(key: ApprovalIslandPresentedKey.self, value: expanded)
    }

    private func panel(for approval: Approval, width: CGFloat, height: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        return ViewThatFits(in: .vertical) {
            panelContents(for: approval)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                panelContents(for: approval)
            }
            .defaultScrollAnchor(.top)
        }
        .frame(width: width)
        .frame(maxHeight: height, alignment: .top)
        .background(.black, in: shape)
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(.white.opacity(0.12), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(0.45), radius: 28, y: 12)
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { dismissed.insert(approval.id) }
    }

    private func panelContents(for approval: Approval) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button { open(approval.chat) } label: {
                    ChatAvatarView(
                        chat: approval.chat,
                        size: 44,
                        state: BotState.forChat(approval.chat, in: session.state),
                        animated: attentionLive && !reduceMotion,
                        comets: attentionLive && !reduceMotion
                    )
                    .id(approval.avatar)
                    .providerBadge(for: approval.chat, avatarSize: 44)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(approval.chat.name)")

                Text("\(approval.chat.name) Needs You")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                Spacer(minLength: 0)
                Button {
                    dismissed.insert(approval.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss Approval")
            }

            if !approval.question.isEmpty {
                Text(approval.question)
                    .font(.body)
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !approval.card.options.isEmpty {
                choices(for: approval)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func choices(for approval: Approval) -> some View {
        let options = approval.card.options
        if !dynamicTypeSize.isAccessibilitySize && options.count == 2 && !approval.card.prefersStackedChoices {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { choiceButtons(for: approval, singleLine: true) }
                VStack(spacing: 8) { choiceButtons(for: approval) }
            }
        } else {
            VStack(spacing: 8) { choiceButtons(for: approval) }
        }
    }

    private func choiceButtons(for approval: Approval, singleLine: Bool = false) -> some View {
        ForEach(approval.card.options.indices, id: \.self) { index in
            let option = approval.card.options[index]
            let refusal = CardStyle.isRefusal(option)
            Button {
                respond(to: approval, with: option)
            } label: {
                Text(approval.card.displayChoice(for: option))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(refusal ? .white : BotPalette.contrastingForeground(for: approval.chat.color))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: singleLine, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(refusal ? .white.opacity(0.16) : BotPalette.color(approval.chat.color))
                    }
            }
            .buttonStyle(.plain)
            .disabled(answering.contains(approval.id))
        }
    }

    private func respond(to presented: Approval, with option: String) {
        guard approval?.id == presented.id, approval?.card == presented.card,
              presented.card.options.contains(option), answering.insert(presented.id).inserted else { return }
        Task { @MainActor in
            defer { answering.remove(presented.id) }
            guard approval?.id == presented.id, approval?.card == presented.card else { return }
            if await session.answer(
                threadId: presented.id.threadID,
                requestId: presented.id.requestID,
                choice: option,
                isPermission: presented.card.isPermission
            ) {
                dismissed.insert(presented.id)
            }
        }
    }
}
