import CompanionCore
import SwiftUI

struct MacConversationStepsButton: View {
    let target: MacComposerTarget
    let visit: UUID
    @EnvironmentObject private var session: MacSession
    @State private var showing = false

    var body: some View {
        Button("Steps") {
            guard session.composerNavigationRevision == visit,
                  session.conversationStepsTarget == target else { return }
            showing = true
        }
        .buttonStyle(.borderless)
        .help("Search Conversation Steps")
        .sheet(isPresented: $showing) {
            MacConversationStepsView(target: target, visit: visit)
        }
    }
}

private struct MacConversationStepsView: View {
    let target: MacComposerTarget
    let visit: UUID
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var display = Display.chronological
    @State private var snapshot: MacConversationTimeline?
    @State private var failure: String?
    @State private var loading = false
    @State private var earlier = false
    @State private var limit = 300
    @State private var refresh = UUID()
    @FocusState private var searching: Bool

    private enum Display: Hashable {
        case chronological, turns, duration
    }

    private var current: Bool {
        session.composerNavigationRevision == visit && session.conversationStepsTarget == target
    }

    private var local: Bool { target.address.host == .nativeThisMac }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Conversation Steps").font(.title2.bold())
                    if current {
                        Text(verbatim: session.activeTitle).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if loading { ProgressView().controlSize(.small).accessibilityLabel("Loading Steps") }
                Button("Refresh", systemImage: "arrow.clockwise") { refresh = UUID() }
                    .disabled(loading || !current)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding()
            Divider()
            if current {
                controls
                if let failure {
                    Text(verbatim: failure).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal).padding(.bottom, 8)
                }
                Divider()
                if let snapshot {
                    results(snapshot)
                } else if loading {
                    ProgressView("Loading Steps…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView("Steps Unavailable", systemImage: "list.bullet")
                }
                Divider()
                footer
            }
        }
        .frame(minWidth: 580, idealWidth: 750, maxWidth: .infinity,
               minHeight: 420, idealHeight: 600, maxHeight: .infinity)
        .task(id: refresh) { await load(refresh) }
        .onAppear { searching = true }
        .onChange(of: current, initial: true) { _, isCurrent in
            if !isCurrent { dismiss() }
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            TextField("Search Steps", text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($searching)
                .accessibilityLabel("Search Steps")
            Button("Find", systemImage: "magnifyingglass") { searching = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .keyboardShortcut("f", modifiers: .command)
            Picker("View", selection: $display) {
                Text("Steps").tag(Display.chronological)
                if !local { Text("Turns").tag(Display.turns) }
                Text("Duration").tag(Display.duration)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
        }
        .padding(12)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(local ? "Loaded messages on This Mac" : "Recorded events for this conversation, including earlier versions")
                if snapshot?.incomplete == true || earlier {
                    Text("Some earlier steps or timings are unavailable.")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            Spacer()
            if !local && earlier && limit < 2_000 {
                Button("Show Earlier Steps") {
                    limit = min(limit * 2, 2_000)
                    refresh = UUID()
                }
                .disabled(loading)
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private func results(_ snapshot: MacConversationTimeline) -> some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = snapshot.steps.filter { step in
            term.isEmpty || step.title.localizedCaseInsensitiveContains(term)
                || step.detail.localizedCaseInsensitiveContains(term)
                || step.status.rawValue.localizedCaseInsensitiveContains(term)
                || step.kind.rawValue.localizedCaseInsensitiveContains(term)
        }
        if rows.isEmpty {
            ContentUnavailableView(
                term.isEmpty ? "No Steps Recorded" : "No Matching Steps",
                systemImage: "list.bullet.rectangle"
            )
        } else {
            let maximum = display == .duration ? rows.compactMap(\.durationMs).max() : nil
            let ordered = display == .duration
                ? rows.sorted { ($0.durationMs ?? -1) > ($1.durationMs ?? -1) }
                : rows
            let groups = Self.groups(ordered, byTurn: display == .turns)
            List {
                ForEach(groups) { group in
                    Section {
                        ForEach(group.rows) { step in
                            MacConversationStepRow(step: step, maximum: maximum, target: target, visit: visit)
                        }
                    } header: {
                        if display == .turns {
                            Text(verbatim: group.title)
                        } else {
                            Text("\(rows.count) Steps")
                        }
                    }
                }
            }
            .listStyle(.inset)
            .id(refresh)
        }
    }

    private struct StepGroup: Identifiable {
        let id: String
        let title: String
        var rows: [MacConversationStep]
    }

    private static func groups(_ rows: [MacConversationStep], byTurn: Bool) -> [StepGroup] {
        guard byTurn else { return [StepGroup(id: "all", title: "", rows: rows)] }
        var groups: [StepGroup] = []
        var positions: [Data: Int] = [:]
        for step in rows {
            if let turn = step.turnID, !turn.isEmpty {
                let key = Data(turn.utf8)
                if let position = positions[key] {
                    groups[position].rows.append(step)
                } else {
                    positions[key] = groups.count
                    groups.append(StepGroup(id: step.id, title: "Turn · " + turn, rows: [step]))
                }
            } else {
                groups.append(StepGroup(id: step.id, title: "No Recorded Turn", rows: [step]))
            }
        }
        return groups
    }

    @MainActor private func load(_ request: UUID) async {
        guard current, refresh == request, !Task.isCancelled else { return }
        loading = true
        snapshot = nil
        earlier = false
        failure = nil
        defer { if refresh == request { loading = false } }
        let page: MacStepPage?
        if local {
            page = nil
        } else {
            guard let client = session.harnessClient else { return }
            do {
                page = try await client.conversationSteps(threadID: target.threadId, limit: limit)
            } catch {
                guard current, refresh == request, !Task.isCancelled else { return }
                failure = "The host couldn’t load the steps.\u{00A0} Refresh to try again."
                return
            }
        }
        guard current, refresh == request, !Task.isCancelled else { return }
        let bot = session.activeBot
        let projection = session.state.macConversationProjection(for: target.threadId)
        let messages = projection.missingActiveLeaf == nil ? projection.visible : []
        let working = bot?.busy == true &&
            (bot?.inflightThreadId ?? bot?.threadId)?.utf8.elementsEqual(target.threadId.utf8) == true
        let roomWorking = session.activeRoom?.isWorking == true &&
            session.activeRoom?.threadId.utf8.elementsEqual(target.threadId.utf8) == true
        let hasEarlier = page?.older ?? (session.state.hasMore[target.threadId] == true)
        // Redacting and matching up to 2,000 events can take longer than a frame.
        let projectionTask = Task.detached(priority: .userInitiated) {
            MacConversationTimeline(
                messages: messages.filter { $0.queued != true && $0.queueId != $0.id },
                page: page, isWorking: working || roomWorking
            )
        }
        let result = await withTaskCancellationHandler {
            await projectionTask.value
        } onCancel: { projectionTask.cancel() }
        guard current, refresh == request, !Task.isCancelled else { return }
        earlier = hasEarlier
        snapshot = result
    }
}

private struct MacConversationStepRow: View {
    let step: MacConversationStep
    let maximum: Int?
    let target: MacComposerTarget
    let visit: UUID
    @EnvironmentObject private var session: MacSession
    @State private var expanded = false
    @State private var request: UUID?
    @State private var details: MacStepDetails?
    @State private var unavailable = false

    private var current: Bool {
        session.composerNavigationRevision == visit && session.conversationStepsTarget == target
    }

    private var symbol: String {
        switch step.kind {
        case .input: "text.bubble"
        case .reply: "bubble.left.fill"
        case .context: "doc.text"
        case .tool: "wrench.and.screwdriver"
        case .error: "exclamationmark.triangle"
        case .turn: "arrow.triangle.2.circlepath"
        case .reasoning: "brain"
        }
    }

    private var status: String {
        switch step.status {
        case .done: "Completed"
        case .failed: "Failed"
        case .running: "Running"
        case .unknown: "Unknown"
        }
    }

    private var canFetch: Bool {
        target.address.host != .nativeThisMac && step.turnID != nil && step.itemID != nil
            && (step.kind == .tool || step.kind == .context)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                expanded.toggle()
                if !expanded {
                    request = nil
                    details = nil
                    unavailable = false
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right")
                        .foregroundStyle(.secondary).font(.caption).frame(width: 11)
                    Image(systemName: symbol).frame(width: 18)
                        .foregroundStyle(step.status == .failed ? Color.red : Color.accentColor)
                        .accessibilityLabel(step.kind.rawValue)
                    Text(verbatim: step.title).fontWeight(.medium).lineLimit(1)
                    Spacer(minLength: 4)
                    if let duration = step.durationMs {
                        Text(verbatim: Self.duration(duration)).monospacedDigit()
                    }
                    Text(step.at, format: .dateTime.hour().minute().second())
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(expanded ? "Hide step details" : "Show step details")
            if let maximum, maximum > 0, let duration = step.durationMs {
                ProgressView(value: Double(duration), total: Double(maximum))
                    .accessibilityLabel("Duration Compared With Longest Visible Step")
                    .accessibilityValue(Self.duration(duration))
                    .padding(.leading, 45)
            }
            if !step.detail.isEmpty {
                Text(verbatim: step.detail)
                    .font(.callout).foregroundStyle(.secondary)
                    .lineLimit(expanded ? nil : 1)
                    .textSelection(.enabled)
                    .padding(.leading, 45)
            }
            if expanded && current {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: step.title).textSelection(.enabled)
                    HStack {
                        Text(step.at, format: .dateTime.month().day().year().hour().minute().second())
                        if step.kind == .turn || step.kind == .tool || step.kind == .reasoning {
                            Text(verbatim: status)
                        }
                        if let input = step.inputTokens { Text("\(input) input tokens") }
                        if let output = step.outputTokens { Text("\(output) output tokens") }
                    }
                    .font(.caption).foregroundStyle(.secondary)
                    if let details {
                        if let input = details.input {
                            field("Input", input.text, input.truncated, input.length)
                        }
                        if let output = details.output {
                            field("Output", output.text, output.truncated, output.length)
                        }
                        if let context = details.text {
                            field("Context", context.text, context.truncated, context.length)
                        }
                    } else if canFetch {
                        if unavailable {
                            Text("The host couldn’t confirm details for this step.")
                                .foregroundStyle(.secondary).font(.caption)
                        }
                        HStack {
                            Button(unavailable ? "Try Again" : "Load Recorded Details") {
                                guard current, request == nil else { return }
                                request = UUID()
                            }
                            .disabled(request != nil)
                            if request != nil { ProgressView().controlSize(.small) }
                        }
                    }
                }
                .padding(.leading, 45)
            }
        }
        .padding(.vertical, 6)
        .task(id: request) {
            if let request { await loadDetails(request) }
        }
    }

    private func field(_ label: String, _ text: String, _ clipped: Bool, _ length: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: label).font(.headline)
            if clipped { Text("Partial record · \(length) original UTF-16 units").font(.caption) }
            Text(verbatim: text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(9)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    private static func duration(_ milliseconds: Int) -> String {
        if milliseconds < 1_000 { return "\(milliseconds) ms" }
        return (Double(milliseconds) / 1_000).formatted(.number.precision(.fractionLength(1))) + " s"
    }

    @MainActor private func loadDetails(_ token: UUID) async {
        defer { if request == token { request = nil } }
        guard !Task.isCancelled, current, expanded, request == token, canFetch,
              let turn = step.turnID, let item = step.itemID, let client = session.harnessClient else { return }
        do {
            let response = try await client.conversationStepDetails(
                threadID: target.threadId, turnID: turn, itemID: item
            )
            guard !Task.isCancelled, current, expanded, request == token else { return }
            details = response
        } catch {
            if !Task.isCancelled, current, expanded, request == token { unavailable = true }
        }
    }
}
