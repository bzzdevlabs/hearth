import AppKit
import SwiftUI

/// What the session runs in: context use, working folder, model, connectors (tool groups and model
/// servers) and the memory the loaded models take.
struct EnvironmentPane: View {
    @Bindable var session: Session
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var branch: String?
    private var models: ModelStore { ModelStore.shared }
    private var settings: AppSettings { AppSettings.shared }
    private var details: ModelDetails? { models.detailsByName[session.model] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                contextSection
                if !ProjectStore.shared.projects.isEmpty || session.projectID != nil { projectSection }
                notesSection
                pluginsSection
                folderSection
                modelSection
                connectorsSection
                serversSection
                memorySection
            }
            .padding(14)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            // Keep memory figures current while the pane is open.
            while !Task.isCancelled {
                await models.refreshRunning()
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
        .task(id: "\(session.workingDirectory.path)|\(session.messages.count)") {
            branch = await Self.gitBranch(session.workingDirectory)
        }
    }

    // MARK: Building blocks

    private func section<Content: View>(_ title: String, _ trailing: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let trailing { Text(trailing).font(.caption2).monospacedDigit().foregroundStyle(.secondary) }
            }
            content()
        }
    }

    private func row(_ label: String, _ value: String, mono: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(.callout).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
            Text(value)
                .font(mono ? .system(size: 12, design: .monospaced) : .callout)
                .textSelection(.enabled)
                .lineLimit(2)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    // MARK: Context

    private var contextSection: some View {
        let limit = session.contextLimit > 0 ? session.contextLimit : settings.numCtx(for: session.model, details: details)
        let used = session.contextTokens
        let fraction = limit > 0 ? min(1, Double(used) / Double(limit)) : 0
        let inContext = max(0, session.messages.count - session.contextStart)
        return section("Context", limit > 0 ? "\(Int((fraction * 100).rounded())) %" : nil) {
            ProgressView(value: fraction)
                .tint(fraction > 0.8 ? .orange : .accentColor)
            Text(used > 0 ? "\(used.formatted()) of \(limit.formatted()) tokens used" : "\(limit.formatted()) tokens available, nothing sent yet")
                .font(.callout).monospacedDigit()
            row("Messages", "\(inContext) in context" + (session.contextStart > 0 ? " · \(session.contextStart) summarised" : ""))
            if !session.prunedIDs.isEmpty {
                row("Trimmed", "\(session.prunedIDs.count) old tool results shortened")
            }
            if session.lastTokensPerSecond > 0 {
                row("Speed", String(format: "%.0f tokens/s on the last answer", session.lastTokensPerSecond))
            }
            Text("When the window fills up, old tool results are shortened first, then older turns are summarised.")
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Project

    private var projectSection: some View {
        let store = ProjectStore.shared
        return section("Project") {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.gearshape").foregroundStyle(Color.accentColor)
                Text(session.project?.name ?? "None").font(.callout.weight(.medium)).lineLimit(1)
                Spacer(minLength: 0)
                Menu("Move to…") {
                    Button("None") { session.move(to: nil) }
                    ForEach(store.sorted) { p in
                        Button { session.move(to: p) } label: {
                            if p.id == session.projectID { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
            Text("Moving a session changes the instructions it gets from the next message on; its folder, model and settings stay as they are.")
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Memory

    /// What the model has saved that applies here; not the memory the models take (see `memorySection`).
    private var notesSection: some View {
        let counts = MemoryStore.shared.counts(projectID: session.projectID)
        return section("Memory") {
            HStack(spacing: 8) {
                Image(systemName: "brain").foregroundStyle(Color.accentColor)
                if !settings.v.memoryEnabled {
                    Text("Off").font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(session.projectID == nil ? "\(counts.global) global" : "\(counts.project) project · \(counts.global) global").font(.callout)
                }
                Spacer(minLength: 0)
                Button("Manage…") {
                    SettingsNav.shared.tab = "memory"
                    openSettings()
                }
                .buttonStyle(.link)
            }
        }
    }

    // MARK: Plugins

    private var pluginsSection: some View {
        let store = PluginStore.shared
        let enabled = store.enabledPlugins.count
        return section("Plugins") {
            HStack(spacing: 8) {
                Image(systemName: "puzzlepiece.extension").foregroundStyle(Color.accentColor)
                Text(store.installed.isEmpty ? "None installed" : "\(enabled) enabled").font(.callout)
                Spacer(minLength: 0)
                Button("Manage…") {
                    SettingsNav.shared.tab = "plugins"
                    openSettings()
                }
                .buttonStyle(.link)
            }
            mcpTools
        }
    }

    /// Tools of the running MCP servers, each with a switch like single tools have. Listed once a session has run.
    @ViewBuilder private var mcpTools: some View {
        let tools = MCPManager.shared.allAgentTools.compactMap { $0 as? MCPAgentTool }
        if !tools.isEmpty {
            let on = tools.filter { !session.disabledTools.contains($0.name) }.count
            VStack(alignment: .leading, spacing: 2) {
                Text("MCP tools · \(min(on, MCPManager.maxToolsPerSession)) of \(tools.count) on").font(.caption).foregroundStyle(.secondary)
                ForEach(tools, id: \.name) { tool in
                    Toggle(isOn: Binding(
                        get: { !session.disabledTools.contains(tool.name) },
                        set: { v in
                            if v { session.disabledTools.remove(tool.name) } else { session.disabledTools.insert(tool.name) }
                            session.touch()
                        })) {
                        Text("\(tool.server): \(tool.tool.name)").font(.caption).lineLimit(1)
                    }
                    .toggleStyle(.checkbox)
                    .help(tool.summary)
                }
            }
        }
    }

    // MARK: Folder

    private var folderSection: some View {
        section("Working folder") {
            HStack(spacing: 8) {
                Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.workingDirectory.lastPathComponent).font(.callout.weight(.medium)).lineLimit(1)
                    Text(session.workingDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.head)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
            }
            if let branch { row("Git branch", branch, mono: true) }
            HStack(spacing: 8) {
                Button("Change…") { session.chooseWorkingFolder() }
                Button("Show files") { session.artifactSelection = nil; session.setShown(.files, true) }
                Button("Open in Finder") { NSWorkspace.shared.open(session.workingDirectory) }
            }
            .controlSize(.small)
            Text("Relative paths in file tools and commands start here. Writing outside this folder always asks first, except in Autonomous mode.")
                .font(.caption).foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Branch name from `.git/HEAD`, without running git.
    private static func gitBranch(_ folder: URL) async -> String? {
        await Task.detached(priority: .utility) {
            var dir = folder.standardizedFileURL
            for _ in 0..<8 {
                let head = dir.appendingPathComponent(".git/HEAD")
                if let text = try? String(contentsOf: head, encoding: .utf8) {
                    let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.hasPrefix("ref: refs/heads/") { return String(line.dropFirst("ref: refs/heads/".count)) }
                    return line.isEmpty ? nil : "detached at " + String(line.prefix(8))
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
            return nil
        }.value
    }

    // MARK: Model

    private var modelSection: some View {
        let effective = settings.effectiveMode(session.permissionMode, model: session.model)
        let server = session.model.isEmpty ? "—"
            : MistralClient.isMistral(session.model) ? "Mistral's servers (cloud)"
            : OMLXServer.isMLX(session.model) ? "Built-in MLX server"
            : OpenAIClient.isRemote(session.model) ? "Other server" : "Ollama"
        var abilities: [String] = []
        if details?.supportsTools ?? false { abilities.append("tools") }
        if details?.supportsThinking ?? false { abilities.append("reasoning") }
        if details?.supportsVision ?? false { abilities.append("vision") }
        return section("Model") {
            row("Model", session.model.isEmpty ? "None chosen" : ModelNames.display(session.model), mono: false)
                .help(session.model)
            row("Runs on", server)
            if MistralClient.isMistral(session.model) { MistralNoticeLine() }
            if !abilities.isEmpty { row("Can use", abilities.joined(separator: ", ")) }
            row("Reasoning", (details?.supportsThinking ?? false) ? session.effort.label : "Not supported by this model")
            row("Permissions", effective.label + (effective != session.permissionMode ? " (limited for this model)" : ""))
            Text(effective.detail).font(.caption).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
            if let helper = Digester.helperModel(sessionModel: session.model) {
                row("Helper", ModelNames.display(helper), mono: false)
                    .help(helper)
            }
            if !session.allowedTools.isEmpty {
                HStack(spacing: 8) {
                    Text("Always allowed: \(session.allowedTools.sorted().joined(separator: ", "))")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Button("Forget") { session.allowedTools.removeAll(); session.touch() }.controlSize(.mini)
                }
            }
        }
    }

    // MARK: Connectors

    private var connectorsSection: some View {
        let supports = details?.supportsTools ?? true
        let active = supports ? ToolRegistry.tools(for: session).count : 0
        return section("Connectors", "\(active) tools on") {
            if !supports {
                Text("The selected model does not support tool calling; it will only chat.")
                    .font(.caption).foregroundStyle(.orange)
            }
            VStack(spacing: 0) {
                ForEach(ToolGroup.allCases) { group in
                    let tools = ToolRegistry.tools(in: group)
                    let on = session.enabledGroups.contains(group)
                    let off = tools.filter { session.disabledTools.contains($0.name) }.count
                    HStack(spacing: 8) {
                        Image(systemName: group.symbol).frame(width: 18).foregroundStyle(on ? Color.accentColor : Color.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(group.label).font(.callout)
                            Text(tools.map(\.name).joined(separator: ", "))
                                .font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.tail)
                        }
                        Spacer(minLength: 6)
                        Text(on ? "\(tools.count - off)/\(tools.count)" : "off")
                            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Toggle("", isOn: Binding(
                            get: { session.enabledGroups.contains(group) },
                            set: { v in
                                if v { session.enabledGroups.insert(group) } else { session.enabledGroups.remove(group) }
                                session.touch()
                            }))
                            .labelsHidden().toggleStyle(.switch).controlSize(.mini)
                    }
                    .padding(.vertical, 5)
                    .help(tools.map { "\($0.name): \($0.summary)" }.joined(separator: "\n"))
                    if group != ToolGroup.allCases.last { Divider() }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 3)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
            Text("Single tools can be switched off from the wrench button under the prompt.")
                .font(.caption).foregroundStyle(.tertiary)
        }
    }

    // MARK: Model servers

    private var serversSection: some View {
        section("Model servers") {
            serverRow("Ollama", state: ollamaState)
            serverRow("MLX (built in)", state: mlxState)
            if !OpenAIClient.baseURL.isEmpty {
                serverRow("Other server", state: (.secondary, OpenAIClient.baseURL))
            }
            if MistralStore.shared.hasKey {
                serverRow("Mistral (cloud)", state: settings.v.offline ? (.gray, "Off: offline mode")
                          : MistralStore.shared.lastError != nil ? (.red, MistralStore.shared.lastError ?? "")
                          : (.orange, "\(MistralStore.shared.models.count) models, on Mistral's servers"))
            }
            Button("Manage models…") { openWindow(id: "models") }.controlSize(.small)
        }
    }

    private func serverRow(_ name: String, state: (Color, String)) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(state.0).frame(width: 7, height: 7)
            Text(name).font(.callout).frame(width: 110, alignment: .leading)
            Text(state.1).font(.callout).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private var ollamaState: (Color, String) {
        switch models.serverState {
        case nil: return (.gray, "Starting…")
        case .running(let version): return (.green, "Running, version \(version)")
        case .missing: return (.orange, "Not installed")
        case .failed(let message): return (.red, "Failed: \(message)")
        }
    }

    private var mlxState: (Color, String) {
        switch models.mlxState {
        case nil: return (.gray, "Starting…")
        case .running: return (.green, "Running on port \(OMLXServer.port)")
        case .missing: return (.orange, "Not installed")
        case .stopped: return (.gray, "Idle (no MLX model yet)")
        case .failed(let message): return (.red, "Failed: \(message)")
        }
    }

    // MARK: Memory

    private var memorySection: some View {
        section("Models in memory", models.running.isEmpty ? nil : models.running.reduce(Int64(0)) { $0 + $1.size }.gigabytes) {
            if models.running.isEmpty {
                Text("No model is loaded.").font(.callout).foregroundStyle(.tertiary)
            }
            ForEach(models.running) { m in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(OpenAIClient.modelID(m.name)).font(.system(size: 12, design: .monospaced)).lineLimit(1).truncationMode(.middle)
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

    /// How much room the rest of the Mac has left, so a heavy model is not a surprise for other apps.
    @ViewBuilder private var memoryRow: some View {
        let m = models.memory
        if m.availableBytes > 0 {
            let tight = m.isTight
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle().fill(m.pressure >= 4 ? Color.red : (tight ? Color.orange : Color.green)).frame(width: 7, height: 7)
                    Text("\(m.availableBytes.gigabytes) of \(m.totalBytes.gigabytes) free for other apps")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if tight {
                    Text(models.running.isEmpty
                         ? "Memory is tight on this Mac right now."
                         : "Memory is tight: other apps may slow down. Unload the model when you are done, or use a smaller one.")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .help("Swap in use: \(m.swapUsedBytes.gigabytes). Models are unloaded automatically after the idle time set in Settings.")
        }
    }
}
