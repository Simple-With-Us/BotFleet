import SwiftUI
import CompanionCore

/// Fleet › Webhooks…:  the webhooks of the host the window shows.
///
/// A webhook receives another tool's events and starts a bot's work for
/// each one.  This is the Mac window's copy of the screen the desktop app
/// has:  the same fields, the same rules, and the same harness routes.
///
/// Creating a webhook, and replacing the private URL that reaches it, are
/// not here.  Each of those answers carries a secret that exists only in
/// that one answer, so both stay in the desktop app.  This window says
/// that plainly, rather than showing an empty setup area.
struct MacWebhooksView: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var webhookToDelete: MacWebhook?
    @State private var workingId: String?
    @State private var notice: String?
    @State private var failure: String?

    /// The deliveries the harness has seen, newest first.  The harness
    /// keeps the last five hundred;  the window shows the last twenty.
    private var recentDeliveries: [MacWebhookAttempt] {
        session.webhookAttempts
            .sorted { $0.receivedAt > $1.receivedAt }
            .prefix(20)
            .map { $0 }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Webhooks")
                    .font(.headline)
                Spacer()
                Text("Receiver: \(receiverText)")
                    .font(.caption)
                    .foregroundStyle(session.webhookIngress?.available == true ? Color.green : Color.secondary)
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

            if let ingress = session.webhookIngress, ingress.available {
                Text("Receiver base: \(ingress.baseUrl)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else if let error = session.webhookIngress?.error {
                Text("The receiver is not ready: \(error)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if session.isLoadingWebhooks && session.webhooks.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Webhooks")
            } else if session.webhooks.isEmpty {
                Text("No webhook yet.\u{00A0} A webhook starts a bot's work when another tool reports an event.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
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

            HStack {
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close the webhook list")
            }
        }
        .padding(20)
        .frame(width: 620)
        //  A window that moves to another host reads that host's webhooks,
        //  so an open sheet never keeps showing the fleet it left.
        .task(id: session.shownHost) { await session.loadWebhooks() }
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
        let working = workingId == webhook.id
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
                .disabled(working)
                .help(webhook.enabled
                      ? "Stop this webhook from starting work"
                      : "Let this webhook start work again")
            }
            Button("Send Test") {
                Task { await sendTest(webhook) }
            }
            .disabled(working || !webhook.canSendTest)
            .help(webhook.canSendTest
                  ? "Send a test request to this webhook"
                  : "Resume this webhook before sending a test request")
            Button("Edit…") { session.presentWebhookEditor(webhook) }
                .disabled(working)
                .help("Change what this webhook does and what it accepts")
            Button("Delete…", role: .destructive) { webhookToDelete = webhook }
                .disabled(working)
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
        guard let ingress = session.webhookIngress else { return "Not Ready" }
        return ingress.available ? "Ready To Receive" : "Not Ready"
    }

    private func toggle(_ webhook: MacWebhook) async {
        workingId = webhook.id
        defer { workingId = nil }
        do {
            try await session.setWebhookEnabled(webhook, enabled: !webhook.enabled)
            notice = webhook.enabled ? "Paused \(webhook.name)." : "Resumed \(webhook.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func sendTest(_ webhook: MacWebhook) async {
        workingId = webhook.id
        defer { workingId = nil }
        do {
            let result = try await session.testWebhook(webhook)
            notice = result.summaryText
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func delete(_ webhook: MacWebhook) async {
        workingId = webhook.id
        defer { workingId = nil }
        do {
            try await session.deleteWebhook(webhook)
            notice = "Deleted \(webhook.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }
}
