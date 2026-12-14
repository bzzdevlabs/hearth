import AppKit
import SwiftUI

/// Everything the agent ran in this session (commands, file operations, web lookups, browser steps,
/// subagents), newest first, each with its input and output.
struct TasksPane: View {
    @Bindable var session: Session
    @State private var filter: Filter = .all
    private var store: SessionStore { SessionStore.shared }

    enum Filter: String, CaseIterable, Identifiable {
        case all, running, failed
        var id: String { rawValue }
        var label: String {
            switch self {
            case .all: return "All"
            case .running: return "Running"
            case .failed: return "Failed"
            }
        }
    }

    struct Run: Identifiable, Equatable {
        let id: String
        let call: ToolCall
    }

    /// The runs that followed one user message.
    struct Turn: Identifiable, Equatable {
        let id: String
        let prompt: String
        let date: Date?
        var runs: [Run] = []
    }

    var body: some View {
        let turns = Self.turns(of: session)
        let all = turns.flatMap(\.runs)
        let running = all.filter { Self.isRunning($0.call) }.count
        let failed = all.filter { $0.call.status == .failed }.count
        let shown = turns.compactMap { t -> Turn? in
            var t = t
            t.runs = t.runs.filter(matches)
            return t.runs.isEmpty ? nil : t
        }
        let others = store.sessions.filter { $0.isBusy && $0.id != session.id }
        VStack(spacing: 0) {
            header(total: all.count, running: running, failed: failed)
            Divider()
            if all.isEmpty && session.subagents.isEmpty && others.isEmpty {
                empty
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if !session.subagents.isEmpty && filter != .failed { subagentsSection }
                        ForEach(shown.reversed()) { turn in
                            turnHeader(turn)
                            ForEach(turn.runs.reversed()) { run in
                                TaskRow(run: run, session: session)
                                Divider().padding(.leading, 36)
                            }
                        }
                        if shown.isEmpty && !all.isEmpty {
                            Text(filter == .running ? "Nothing is running." : "Nothing failed.")
                                .font(.callout).foregroundStyle(.tertiary).padding(14)
                        }
                        if !others.isEmpty { othersSection(others) }
                    }
                    .padding(.bottom, 10)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func matches(_ run: Run) -> Bool {
        switch filter {
        case .all: return true
        case .running: return Self.isRunning(run.call)
        case .failed: return run.call.status == .failed || run.call.status == .denied
        }
    }

    static func isRunning(_ c: ToolCall) -> Bool {
        c.status == .running || c.status == .awaitingApproval || c.status == .pending
    }

    /// Runs grouped by the user message they answer. Updates of the to-do list are left out: the list
    /// itself is shown above the prompt.
    static func turns(of session: Session) -> [Turn] {
        var out: [Turn] = []
        func visit(_ m: ChatMessage) {
            if m.role == .user, !m.hidden {
                let text = m.content.isEmpty ? (m.attachments?.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") ?? "Images") : m.content
                out.append(Turn(id: m.id.uuidString, prompt: text, date: m.createdAt))
                return
            }
            guard m.role == .assistant else { return }
            for (i, c) in m.toolCalls.enumerated() where c.name != InternalTools.updateTasks {
                if out.isEmpty { out.append(Turn(id: "start", prompt: "", date: nil)) }
                out[out.count - 1].runs.append(Run(id: "\(m.id.uuidString)-\(i)", call: c))
            }
        }
        session.messages.forEach(visit)
        if let live = session.live { visit(live) }
        return out
    }

    // MARK: Pieces

    private func header(total: Int, running: Int, failed: Int) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Tasks").font(.callout.weight(.semibold))
                Text(total == 0 ? "Nothing ran yet"
                     : "\(total) ran" + (running > 0 ? " · \(running) running" : "") + (failed > 0 ? " · \(failed) failed" : ""))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer(minLength: 6)
            Picker("", selection: $filter) {
                ForEach(Filter.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "list.bullet.rectangle")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No tasks yet").font(.headline).foregroundStyle(.secondary)
            Text("Commands, file operations, web lookups and subagents the agent runs in this session appear here with their output.")
                .font(.callout)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func sectionTitle(_ text: String, _ trailing: String? = nil) -> some View {
        HStack {
            Text(text.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            if let trailing { Text(trailing).font(.caption2).monospacedDigit().foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 5)
    }

    private func turnHeader(_ turn: Turn) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "text.bubble").font(.caption2).foregroundStyle(.tertiary)
            Text(turn.prompt.isEmpty ? "Session start" : turn.prompt.replacingOccurrences(of: "\n", with: " "))
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 6)
            if let d = turn.date {
                Text(d.formatted(date: .omitted, time: .shortened)).font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 5)
    }

    private var subagentsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Subagents", "\(session.subagents.filter { $0.status == .running }.count) running")
            ForEach(session.subagents.reversed()) { run in
                if filter != .running || run.status == .running {
                    SubagentCard(run: run).padding(.horizontal, 10)
                }
            }
        }
    }

    private func othersSection(_ busy: [Session]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("Other sessions", "\(busy.count) active")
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
                    .padding(.horizontal, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - One run

private struct TaskRow: View {
    let run: TasksPane.Run
    let session: Session
    @State private var fullOutput = false
    @State private var copied = false

    private var call: ToolCall { run.call }
    private static let expandAll = Automation.flag("--expand-tasks")

    var body: some View {
        let expanded = session.expandedTasks.contains(run.id) != Self.expandAll
        VStack(alignment: .leading, spacing: 0) {
            Button {
                session.expandedTasks.formSymmetricDifference([run.id])
            } label: {
                HStack(spacing: 8) {
                    status.frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(StepSummary.title(call))
                            .font(.callout)
                            .foregroundStyle(call.status == .failed ? Color.red : Color.primary)
                            .lineLimit(expanded ? 4 : 1)
                            .truncationMode(.middle)
                            .multilineTextAlignment(.leading)
                        Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    timing
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded { details }
        }
    }

    private var subtitle: String {
        let group = ToolRegistry.find(call.name)?.group.label ?? "Tool"
        let state: String
        switch call.status {
        case .pending: state = "queued"
        case .awaitingApproval: state = "waiting for approval"
        case .running: state = "running"
        case .done: state = call.result.map { "\(FileChange.lines($0)) lines of output" } ?? "done"
        case .failed: state = "failed"
        case .denied: state = "denied"
        }
        return "\(group) · \(call.name) · \(state)"
    }

    @ViewBuilder private var status: some View {
        switch call.status {
        case .pending: Image(systemName: "circle.dotted").foregroundStyle(.tertiary)
        case .awaitingApproval: Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
        case .running: ProgressView().controlSize(.small).scaleEffect(0.7)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
        case .denied: Image(systemName: "nosign").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var timing: some View {
        if let d = call.duration {
            Text(StepSummary.duration(d)).font(.caption).monospacedDigit().foregroundStyle(.tertiary)
        } else if call.status == .running, let start = call.startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(StepSummary.duration(Date().timeIntervalSince(start)))
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            if call.label != nil, let p = call.preview {
                Text(p).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let start = call.startedAt {
                Text("Started \(start.formatted(date: .abbreviated, time: .standard))")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Text("Input").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            block(call.arguments.jsonString(pretty: true).clipped(6000), failed: false)
            HStack {
                Text("Output").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let result = call.result, !result.isEmpty {
                    Button(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(result, forType: .string)
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            if let result = call.result {
                let shown = fullOutput ? result.clipped(120_000) : Self.head(result)
                block(shown.isEmpty ? "(no output)" : shown, failed: call.status == .failed)
                if shown.count < result.count || fullOutput {
                    Button(fullOutput ? "Show less" : "Show all \(FileChange.lines(result)) lines") { fullOutput.toggle() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            } else {
                Text(TasksPane.isRunning(call) ? "Still running…" : "No output was recorded.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.leading, 36)
        .padding(.trailing, 12)
        .padding(.bottom, 10)
    }

    private func block(_ text: String, failed: Bool) -> some View {
        Text(text)
            .font(.system(size: 11.5, design: .monospaced))
            .foregroundStyle(failed ? Color.red : Color.primary)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
    }

    /// First 40 lines / 4,000 characters.
    static func head(_ s: String) -> String {
        var count = 0
        var end = s.endIndex
        for i in s.indices where s[i] == "\n" {
            count += 1
            if count == 40 { end = i; break }
        }
        let cut = String(s[..<end])
        return cut.count > 4000 ? String(cut.prefix(4000)) : cut
    }
}

// MARK: - Subagent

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
                    .lineLimit(60)
                    .padding(.leading, 20)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
    }
}
