import SwiftUI
import CompanionCore

/// Fleet › Webhooks shows the selected connection's available surface.
struct MacWebhooksView: View {
    @EnvironmentObject private var session: MacSession

    var body: some View {
        if let target = session.automationPanelTarget {
            switch target.source {
            case .savedWebhooks:
                MacSavedWebhooksView(target: target)
                    .id(target.generation)
            case .harness:
                MacHostedWebhooksView(target: target)
                    .id(target.generation)
            }
        } else {
            MacAutomationUnavailableView(title: "Webhooks", message: "Connect to view webhooks.")
        }
    }
}

private struct MacSavedWebhooksView: View {
    let target: MacAutomationPanelTarget
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Saved Webhooks")
                .font(.headline)
            Text("These definitions are saved on This Mac.\u{00A0} A BotFleet Server is required to receive events and manage webhooks.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if (session.isLoadingWebhooks && session.savedWebhooks.isEmpty)
                || (!session.hasLoadedWebhooks(on: target) && session.webhookActionErrorMessage == nil) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Saved Webhooks")
            } else if session.hasLoadedWebhooks(on: target) && session.savedWebhooks.isEmpty {
                Text("No webhooks are saved on This Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if session.hasLoadedWebhooks(on: target) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(session.savedWebhooks) { webhook in
                            let bot = session.state.bots.first { $0.id.utf8.elementsEqual(webhook.botId.utf8) }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(webhook.name)
                                    .font(.body.weight(.medium))
                                Text(bot?.name ?? "Bot Unavailable")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(webhook.savedEnabled ? "Saved as Enabled" : "Saved as Disabled")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
            }

            if let message = session.webhookActionErrorMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Retry") { Task { await session.loadWebhooks(on: target) } }
            }
            HStack {
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .task { await session.loadWebhooks(on: target) }
    }
}

/// Hosted management uses the existing harness API. Creating or replacing
/// private delivery URLs still belongs to the desktop web interface.
private struct MacHostedWebhooksView: View {
    let target: MacAutomationPanelTarget
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var webhookToDelete: MacWebhook?
    @State private var working: Set<String> = []
    @State private var notice: String?
    @State private var failure: String?

    /// The deliveries the harness has seen, newest first.  The harness
    /// keeps the last five hundred;  the window shows the last twenty.
    private var recentDeliveries: [MacWebhookAttempt] {
        guard session.hasLoadedWebhooks(on: target) else { return [] }
        return session.webhookAttempts
            .sorted { $0.receivedAt > $1.receivedAt }
            .prefix(20)
            .map { $0 }
    }

    private var ingress: MacWebhookIngress? {
        session.hasLoadedWebhooks(on: target) ? session.webhookIngress : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Webhooks")
                    .font(.headline)
                Spacer()
                Text("Receiver: \(receiverText)")
                    .font(.caption)
                    .foregroundStyle(ingress?.available == true ? Color.green : Color.secondary)
            }

            Text("A webhook starts a bot's work when another tool reports an event.\u{00A0} BotFleet receives the request on \(session.routineHostLabel) and runs the bot you chose.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            //  The private URL exists only in the answer that creates or
            //  replaces a webhook, and this window never asks for one.
            //  Saying so is the honest answer; an empty setup box is not.
            Text("The private URL that reaches a webhook is shown once, when the desktop app creates it or replaces it.\u{00A0} This window cannot show it, so it has no setup command.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let ingress, ingress.available {
                Text("Receiver base: \(ingress.baseUrl)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else if let error = ingress?.error {
                Text("The receiver is not ready: \(error)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if (session.isLoadingWebhooks && session.webhooks.isEmpty)
                || (!session.hasLoadedWebhooks(on: target) && session.webhookActionErrorMessage == nil) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Webhooks")
            } else if session.hasLoadedWebhooks(on: target) && session.webhooks.isEmpty {
                Text("No webhook yet.\u{00A0} A webhook starts a bot's work when another tool reports an event.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if session.hasLoadedWebhooks(on: target) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(session.webhooks) { webhook in
                            row(for: webhook)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 280)
            }

            if !recentDeliveries.isEmpty {
                Text("Recent Deliveries")
                    .font(.headline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(recentDeliveries) { attempt in
                            deliveryRow(for: attempt)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
            }

            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = failure ?? session.webhookActionErrorMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.webhookActionErrorMessage != nil {
                Button("Retry") { Task { await session.loadWebhooks(on: target) } }
            }

            HStack {
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close the webhook list")
            }
        }
        .padding(20)
        .frame(width: 620)
        .task { await session.loadWebhooks(on: target) }
        .sheet(item: $session.webhookEditor) { target in
            MacWebhookEditorSheet(target: target)
        }
        .confirmationDialog(
            "Delete \(webhookToDelete?.name ?? "this webhook")?",
            isPresented: Binding(
                get: { webhookToDelete != nil },
                set: { if !$0 { webhookToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Webhook", role: .destructive) {
                guard let webhook = webhookToDelete else { return }
                webhookToDelete = nil
                Task { await delete(webhook) }
            }
        } message: {
            Text("The webhook stops.\u{00A0} Its delivery log goes with it.\u{00A0} Work it already started stays.")
        }
    }

    /// One webhook:  what it is, what it has done, and what can be done to
    /// it.
    private func row(for webhook: MacWebhook) -> some View {
        let bot = session.state.bot(webhook.botId)
        let isWorking = working.contains(webhook.id)
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(webhook.name)
                    .font(.body.weight(.medium))
                Text("\(bot?.name ?? "Deleted bot") · \(runLocation(for: webhook)) · \(webhook.statusText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Deliveries: \(webhook.deliveryCount) · Last: \(webhook.lastReceivedText())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if webhook.verificationPending == true {
                    Text("This webhook waits for a request before it runs anything.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                //  The harness keeps the first authenticated request it
                //  captured while it waited, and the desktop app shows it.
                //  A webhook that is already running has nothing to show.
                if let sample = webhook.verificationSample, !webhook.enabled {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Request Received · \(sample.eventText) · \(sample.receivedText())")
                            .font(.caption.weight(.medium))
                        Text(sample.preview.isEmpty ? "No message text" : sample.preview)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Spacer(minLength: 8)
            if webhook.verificationPending == true {
                Image(systemName: "hourglass.circle.fill")
                    .foregroundStyle(Color.orange)
                    .help("Waiting For Test")
                    .accessibilityLabel("Waiting For Test")
            } else if !webhook.enabled {
                Image(systemName: "pause.circle.fill")
                    .foregroundStyle(Color.orange)
                    .help("Paused")
                    .accessibilityLabel("Paused")
            }
            //  The desktop app offers no on or off while the harness is
            //  still waiting for this webhook's first request.
            if webhook.verificationPending != true {
                Button(webhook.enabled ? "Pause" : "Resume") {
                    Task { await toggle(webhook) }
                }
                .disabled(isWorking)
                .help(webhook.enabled
                      ? "Stop this webhook from starting work"
                      : "Let this webhook start work again")
            }
            Button("Send Test") {
                Task { await sendTest(webhook) }
            }
            .disabled(isWorking || !webhook.canSendTest)
            .help(webhook.canSendTest
                  ? "Send a test request to this webhook"
                  : "Resume this webhook before sending a test request")
            Button("Edit…") {
                failure = nil
                session.presentWebhookEditor(webhook, on: target)
            }
                .disabled(isWorking)
                .help("Change what this webhook does and what it accepts")
            Button("Delete…", role: .destructive) { webhookToDelete = webhook }
                .disabled(isWorking)
                .help("Remove this webhook")
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// One delivery:  what arrived, when, and what the harness did with it.
    private func deliveryRow(for attempt: MacWebhookAttempt) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(webhookName(for: attempt)) · \(attempt.eventText)")
                    .font(.caption.weight(.medium))
                Text(attempt.reason ?? attempt.preview ?? "No message text")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text(attempt.receivedText())
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(attempt.outcomeText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// The name of the webhook a delivery arrived for.
    private func webhookName(for attempt: MacWebhookAttempt) -> String {
        session.webhooks.first { $0.id == attempt.webhookId }?.name ?? "Deleted webhook"
    }

    /// Where the bot's work runs:  a cloud desktop, or the computer the
    /// window shows -- which is a server's own setup when a server is shown.
    private func runLocation(for webhook: MacWebhook) -> String {
        webhook.runOn == MacWebhookEditorModel.cloudRunOn ? "Cloud desktop" : session.routineHostLabel
    }

    /// Whether the receiver is up, in the window's words.
    private var receiverText: String {
        guard let ingress else { return "Not Ready" }
        return ingress.available ? "Ready To Receive" : "Not Ready"
    }

    private func toggle(_ webhook: MacWebhook) async {
        guard working.insert(webhook.id).inserted else { return }
        defer { working.remove(webhook.id) }
        do {
            try await session.setWebhookEnabled(webhook, enabled: !webhook.enabled, on: target)
            notice = webhook.enabled ? "Paused \(webhook.name)." : "Resumed \(webhook.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func sendTest(_ webhook: MacWebhook) async {
        guard working.insert(webhook.id).inserted else { return }
        defer { working.remove(webhook.id) }
        do {
            let result = try await session.testWebhook(webhook, on: target)
            notice = result.summaryText
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func delete(_ webhook: MacWebhook) async {
        guard working.insert(webhook.id).inserted else { return }
        defer { working.remove(webhook.id) }
        do {
            try await session.deleteWebhook(webhook, on: target)
            notice = "Deleted \(webhook.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }
}

struct MacAutomationUnavailableView: View {
    let title: String
    let message: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
