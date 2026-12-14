import SwiftUI

/// Task monitoring: this session's task list, subagents and context, plus activity across all sessions.
struct InspectorView: View {
    @Bindable var session: Session
    private var models: ModelStore { ModelStore.shared }
    private var store: SessionStore { SessionStore.shared }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                tasksSection
                if !recentCalls.isEmpty { stepsSection }
                if !session.subagents.isEmpty { subagentsSection }
                contextSection
                activitySection
                modelsSection
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            // Keep memory figures current while the pane is open.
            while !Task.isCancelled {
                await models.refreshRunning()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
    }

    private func header(_ title: String, _ trailing: String? = nil) -> some View {
        HStack {
            Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            if let trailing { Text(trailing).font(.caption2).monospacedDigit().foregroundStyle(.secondary) }
        }
    }

    // MARK: Tasks

    private var tasksSection: some View {
        let done = session.tasks.filter { $0.status == .completed }.count
        return VStack(alignment: .leading, spacing: 8) {
            header("Tasks", session.tasks.isEmpty ? nil : "\(done)/\(session.tasks.count)")
            if session.tasks.isEmpty {
                Text("The agent lists its plan here when a job has several steps.")
                    .font(.caption).foregroundStyle(.tertiary)
            } else {
                ProgressView(value: Double(done), total: Double(max(session.tasks.count, 1)))
                    .progressViewStyle(.linear)
                ForEach(session.tasks) { task in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Group {
                            switch task.status {
                            case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                            case .inProgress: Image(systemName: "circle.lefthalf.filled").foregroundStyle(Color.accentColor)
                            case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
                            }
                        }
                        .font(.callout)
                        Text(task.title)
                            .font(.callout)
                            .fontWeight(task.status == .inProgress ? .medium : .regular)
                            .foregroundStyle(task.status == .completed ? .secondary : .primary)
                            .strikethrough(task.status == .completed, color: .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: Recent steps

    private var recentCalls: [ToolCall] {
        var out: [ToolCall] = []
        for m in session.messages.reversed() {
            for c in m.toolCalls.reversed() where c.name != InternalTools.updateTasks {
                out.append(c)
                if out.count == 6 { return out.reversed() }
            }
        }
        return out.reversed()
    }

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            header("Recent steps")
            ForEach(recentCalls) { c in
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Group {
                        switch c.status {
                        case .running: Image(systemName: "circle.lefthalf.filled").foregroundStyle(Color.accentColor)
                        case .done: Image(systemName: "checkmark").foregroundStyle(.green)
                        case .failed: Image(systemName: "xmark").foregroundStyle(.red)
                        case .denied: Image(systemName: "nosign").foregroundStyle(.secondary)
                        case .awaitingApproval: Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                        case .pending: Image(systemName: "circle.dotted").foregroundStyle(.tertiary)
                        }
                    }
                    .font(.caption)
                    .frame(width: 13)
                    Text(c.label ?? c.preview ?? c.name)
                        .font(.caption)
                        .foregroundStyle(c.status == .running ? .primary : .secondary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    if let d = c.duration, d >= 1 {
                        Text(String(format: "%.0fs", d)).font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
                    }
                }
            }
        }
    }

    // MARK: Subagents

    private var subagentsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            header("Subagents", "\(session.subagents.filter { $0.status == .running }.count) running")
            ForEach(session.subagents.reversed()) { run in
                SubagentCard(run: run)
            }
        }
    }

    // MARK: Context

    private var contextSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            header("Context")
            if session.contextLimit > 0 {
                ProgressView(value: min(Double(session.contextTokens), Double(session.contextLimit)), total: Double(session.contextLimit))
                    .tint(Double(session.contextTokens) > Double(session.contextLimit) * 0.8 ? .orange : .accentColor)
                Text("\(session.contextTokens.formatted()) of \(session.contextLimit.formatted()) tokens")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            } else {
                Text("Not measured yet.").font(.caption).foregroundStyle(.tertiary)
            }
            if session.contextSummary != nil {
                Label("Older turns were summarised", systemImage: "arrow.down.right.and.arrow.up.left")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.lastTokensPerSecond > 0 {
                Text(String(format: "Last speed: %.0f tokens/s", session.lastTokensPerSecond))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Activity across sessions

    private var activitySection: some View {
        let busy = store.sessions.filter(\.isBusy)
        return VStack(alignment: .leading, spacing: 8) {
            header("All sessions", busy.isEmpty ? "idle" : "\(busy.count) active")
            if busy.isEmpty {
                Text("Nothing is running.").font(.caption).foregroundStyle(.tertiary)
            }
            ForEach(busy) { s in
                Button { store.selectedID = s.id } label: {
                    HStack(alignment: .top, spacing: 7) {
                        if s.state == .waitingApproval {
                            Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.caption)
                        } else {
                            ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 13, height: 13)
                        }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(.callout).lineLimit(1)
                            Text(s.state == .waitingApproval ? "Needs your approval" : (s.statusText.isEmpty ? "Working…" : s.statusText))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button { s.stop() } label: { Image(systemName: "stop.fill").font(.caption2) }
                            .buttonStyle(.borderless).help("Stop")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: Models in memory

    private var modelsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            header("Models in memory", models.running.isEmpty ? nil : models.running.reduce(Int64(0)) { $0 + $1.size }.gigabytes)
            if models.running.isEmpty {
                Text("No model is loaded.").font(.caption).foregroundStyle(.tertiary)
            }
            ForEach(models.running) { m in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(OpenAIClient.modelID(m.name)).font(.system(size: 11.5, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                        Text("\(m.size.gigabytes) · \(m.contextLength.formatted()) ctx" + (m.sizeVRAM < m.size ? " · partly on CPU" : ""))
                            .font(.caption).foregroundStyle(m.sizeVRAM < m.size ? .orange : .secondary)
                    }
                    Spacer()
                    Button("Unload") { Task { await models.unload(m.name) } }
                        .controlSize(.mini)
                }
            }
            memoryRow
            let pulls = models.pulls.filter { $0.value.isActive }
            ForEach(pulls.keys.sorted(), id: \.self) { tag in
                if let p = pulls[tag] {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Downloading \(tag)").font(.caption).lineLimit(1).truncationMode(.middle)
                        ProgressView(value: p.fraction)
                    }
                }
            }
        }
    }
}

extension InspectorView {
    /// How much room the rest of the Mac has left, so a heavy model is not a surprise for other apps.
    @ViewBuilder fileprivate var memoryRow: some View {
        let m = models.memory
        if m.availableBytes > 0 {
            let tight = m.isTight
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle().fill(m.pressure >= 4 ? Color.red : (tight ? Color.orange : Color.green)).frame(width: 6, height: 6)
                    Text("\(m.availableBytes.gigabytes) of \(m.totalBytes.gigabytes) free for other apps")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if tight {
                    Text(models.running.isEmpty
                         ? "Memory is tight on this Mac right now."
                         : "Memory is tight: other apps may slow down. Unload the model when you are done, or use a smaller one.")
                        .font(.caption2).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.top, 2)
            .help("Swap in use: \(m.swapUsedBytes.gigabytes). Models are unloaded automatically after the idle time set in Settings.")
        }
    }
}

private struct SubagentCard: View {
    let run: SubagentRun
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button { expanded.toggle() } label: {
                HStack(alignment: .top, spacing: 7) {
                    Group {
                        switch run.status {
                        case .running: ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 13, height: 13)
                        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                        case .cancelled: Image(systemName: "nosign").foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(run.label).font(.callout.weight(.medium)).lineLimit(2)
                        Text(run.activity).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            let elapsed = Int((run.finishedAt ?? Date()).timeIntervalSince(run.startedAt))
                            Text("\(run.steps) steps · \(run.toolCalls) tool calls · \(run.tokens.formatted()) tok · \(elapsed)s")
                                .font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                Text(run.result.isEmpty ? run.prompt : run.result)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(40)
                    .padding(.leading, 20)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}
