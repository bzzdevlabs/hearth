import AppKit
import SwiftUI

/// Lets other views open Settings on a given tab.
@MainActor
@Observable
final class SettingsNav {
    static let shared = SettingsNav()
    var tab = Automation.value("--settings-tab") ?? "general"
}

struct SettingsView: View {
    var body: some View {
        @Bindable var nav = SettingsNav.shared
        TabView(selection: $nav.tab) {
            GeneralSettings().tabItem { Label("General", systemImage: "gearshape") }.tag("general")
            PermissionSettings().tabItem { Label("Permissions", systemImage: "hand.raised") }.tag("permissions")
            ModelSettings().tabItem { Label("Models", systemImage: "cpu") }.tag("models")
            ProjectSettings().tabItem { Label("Projects", systemImage: "folder.badge.gearshape") }.tag("projects")
            MemorySettings().tabItem { Label("Memory", systemImage: "brain") }.tag("memory")
            PluginSettings().tabItem { Label("Plugins", systemImage: "puzzlepiece.extension") }.tag("plugins")
            AccountSettings().tabItem { Label("Account", systemImage: "person.crop.circle") }.tag("account")
        }
        .frame(width: 620, height: 520)
        .onChange(of: AppSettings.shared.v) { AppSettings.shared.save() }
    }
}

private struct GeneralSettings: View {
    private var models: ModelStore { ModelStore.shared }

    private var updateStatus: String {
        let updater = Updater.shared
        let current = Updater.currentVersion
        switch updater.phase {
        case .checking: return "\(current) · checking…"
        case .available(let r): return "\(current) · \(r.version) is available"
        case .downloading(let r), .installing(let r): return "\(current) · installing \(r.version)…"
        case .failed(let message): return "\(current) · \(message)"
        case .upToDate: return "\(current) · up to date"
        case .idle:
            guard let last = updater.lastChecked else { return current }
            return "\(current) · checked \(last.formatted(.relative(presentation: .named)))"
        }
    }

    var body: some View {
        @Bindable var settings = AppSettings.shared
        Form {
            Section("New sessions") {
                Picker("Model", selection: $settings.v.defaultModel) {
                    if settings.v.defaultModel.isEmpty { Text("None").tag("") }
                    ForEach(models.offered) { Text(ModelNames.display($0.name) + MistralLabels.suffix($0.name)).tag($0.name) }
                }
                Picker("Reasoning", selection: $settings.v.defaultEffort) {
                    ForEach(Effort.allCases) { Text($0.label).tag($0) }
                }
                Picker("Permissions", selection: $settings.v.defaultPermission) {
                    ForEach(PermissionMode.allCases) { Text($0.label).tag($0) }
                }
                LabeledContent("Working folder") {
                    HStack {
                        Text(settings.workingDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        Button("Choose…") { chooseFolder() }
                    }
                }
                LabeledContent("Tools") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(ToolGroup.allCases) { g in
                            Toggle(g.label, isOn: Binding(
                                get: { settings.v.defaultGroups.contains(g) },
                                set: { on in
                                    if on { if !settings.v.defaultGroups.contains(g) { settings.v.defaultGroups.append(g) } }
                                    else { settings.v.defaultGroups.removeAll { $0 == g } }
                                }))
                            .toggleStyle(.checkbox)
                        }
                    }
                }
            }
            Section("Working offline") {
                Toggle("Offline mode", isOn: $settings.v.offline)
                Text("Nothing leaves this Mac: web search and fetch are removed from the tools, downloads and the update check are off, the model is told there is no network, and the MLX server is started so that it contacts nothing (this last part applies the next time Hearth starts).")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Check the work before finishing", isOn: $settings.v.verifyBeforeFinish)
                Text("When the model says it is done after changing files, Hearth runs the folder's build and tests (Go, Rust, TypeScript, Python, make) and hands back any failure. In Autonomous mode Hearth runs them itself; in the other modes it asks the model to.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $settings.v.autoUpdateCheck)
                    .disabled(settings.v.offline)
                LabeledContent("This version") {
                    HStack {
                        Text(updateStatus).foregroundStyle(.secondary).lineLimit(2)
                        Button("Check Now") { Task { await Updater.shared.check(userInitiated: true) } }
                            .disabled(Updater.shared.phase == .checking)
                    }
                }
                Text("Hearth asks before installing anything. An update is downloaded from the project's GitHub releases, checked against its published SHA-256 checksum, installed in place of this copy, and Hearth reopens.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Helper models") {
                Picker("Titles and web digests", selection: $settings.v.utilityModel) {
                    Text("Same as the session").tag("")
                    ForEach(models.offered) { Text(ModelNames.display($0.name) + MistralLabels.suffix($0.name)).tag($0.name) }
                }
                Picker("Subagents", selection: $settings.v.subagentModel) {
                    Text("Same as the session").tag("")
                    ForEach(models.offered) { Text(ModelNames.display($0.name) + MistralLabels.suffix($0.name)).tag($0.name) }
                }
                Toggle("Summarise web pages with the helper model", isOn: $settings.v.digestWeb)
                Toggle("Keep the default and helper models loaded", isOn: $settings.v.keepLoaded)
                Text("A different helper model is loaded next to the session's model and uses extra memory. With web summaries on, a small helper reads fetched pages and search results and hands the session's model a short digest, which keeps its context free. They need a helper other than the session's model.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("MLX server") {
                LabeledContent("Status") {
                    switch models.mlxState {
                    case .running:
                        Text("Running on port \(String(OMLXServer.port))" + (models.mlxKernels == false ? " · without native kernels" : models.mlxKernels == true ? " · native kernels" : ""))
                            .foregroundStyle(.secondary)
                            .help(models.mlxKernels == false ? "This oMLX build lacks its native kernels: prompts are read about a third slower. The oMLX app (github.com/jundot/omlx) includes them; with it in Applications, Hearth uses it." : "")
                    case .missing: Text("oMLX is not installed (brew install jundot/omlx/omlx)").foregroundStyle(.secondary).textSelection(.enabled)
                    case .stopped: Text("Idle: no MLX model installed").foregroundStyle(.secondary)
                    case .failed(let m): Text(m).foregroundStyle(.red)
                    case nil: Text("Starting…").foregroundStyle(.secondary)
                    }
                }
                Picker("Prompt cache on disk", selection: $settings.v.mlxCacheGB) {
                    ForEach([1, 2, 4, 8, 16], id: \.self) { Text("up to \($0) GB").tag($0) }
                }
                Picker("Memory left to other apps", selection: $settings.v.mlxMemoryGuard) {
                    Text("Generous (about 20%)").tag("safe")
                    Text("Balanced (about 8%)").tag("balanced")
                    Text("Minimal (about 2%)").tag("aggressive")
                }
                .help("With a model close to the size of the free memory, the server refuses requests when other apps grow (a virtual machine, a browser). Minimal lets the model keep working; other apps may slow down.")
                Text("Hearth runs its own oMLX server for MLX models, with its data in ~/.hearth/omlx and models in ~/.hearth/models, and stops it on quit. The prompt cache lets long conversations resume without re-reading them; a new limit applies the next time Hearth starts.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Other model server") {
                TextField("OpenAI-compatible URL", text: $settings.v.openAIBaseURL, prompt: Text("http://127.0.0.1:8000"))
                    .autocorrectionDisabled()
                SecureField("API key (optional)", text: $settings.v.openAIKey)
                Text("Models of a second local server (oMLX, LM Studio, llama.cpp) appear in the model menu next to Ollama's. Downloads, unloading and context length for them are managed in that server.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            MistralSettingsSection()
            Section("Limits") {
                Picker("Context length", selection: $settings.v.defaultNumCtx) {
                    ForEach([8192, 16384, 32768, 49152, 65536, 131_072], id: \.self) { Text("\($0.formatted()) tokens").tag($0) }
                }
                Stepper("Stop after \(settings.v.maxSteps) steps per turn", value: $settings.v.maxSteps, in: 5...200, step: 5)
                Picker("Keep models in memory", selection: $settings.v.keepAliveMinutes) {
                    Text("Unload after each reply").tag(0)
                    ForEach([2, 5, 10, 30, 60], id: \.self) { Text("\($0) minutes after last use").tag($0) }
                }
                Text("Longer context lets the agent keep more of a task in view but uses more memory and loads more slowly. A loaded model holds its memory until it is unloaded, so a shorter time gives memory back to other apps sooner; the next message then waits for the model to load again.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            AppSettings.shared.v.defaultWorkingDirectory = url.path
        }
    }
}

private struct PermissionSettings: View {
    var body: some View {
        @Bindable var settings = AppSettings.shared
        Form {
            Section("Modes") {
                ForEach(PermissionMode.allCases) { mode in
                    LabeledContent {
                        Text(mode.detail).font(.caption).foregroundStyle(.secondary)
                            .frame(maxWidth: 380, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    } label: {
                        Label(mode.label, systemImage: mode.symbol)
                    }
                }
            }
            ForEach(ToolGroup.allCases) { group in
                Section(group.label) {
                    ForEach(ToolRegistry.tools(in: group), id: \.name) { tool in
                        Picker(selection: Binding(
                            get: { settings.v.toolRules[tool.name] ?? .followMode },
                            set: { settings.v.toolRules[tool.name] = $0 == .followMode ? nil : $0 })) {
                            ForEach(ToolRule.allCases) { Text($0.label).tag($0) }
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(tool.name).font(.system(size: 12, design: .monospaced))
                                Text(riskText(tool.risk)).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .help(tool.summary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func riskText(_ r: ToolRisk) -> String {
        switch r {
        case .safe: return "No effect outside the app"
        case .read: return "Reads files"
        case .write: return "Changes files"
        case .execute: return "Runs commands"
        case .network: return "Uses the internet"
        case .browser: return "Drives the browser"
        }
    }
}

private struct ModelSettings: View {
    private var models: ModelStore { ModelStore.shared }

    var body: some View {
        @Bindable var settings = AppSettings.shared
        Form {
            if models.installed.isEmpty {
                Text("No models installed.").foregroundStyle(.secondary)
            }
            ForEach(models.installed) { m in
                Section {
                    Picker("Most autonomy allowed", selection: Binding(
                        get: { settings.v.modelProfiles[m.name]?.maxPermission },
                        set: { update(m.name) { $0.maxPermission = $1 } ($0) })) {
                        Text("No limit").tag(PermissionMode?.none)
                        ForEach(PermissionMode.allCases) { Text($0.label).tag(PermissionMode?.some($0)) }
                    }
                    Picker("Reasoning for new sessions", selection: Binding(
                        get: { settings.v.modelProfiles[m.name]?.defaultEffort },
                        set: { update(m.name) { $0.defaultEffort = $1 } ($0) })) {
                        Text("Default").tag(Effort?.none)
                        ForEach(Effort.allCases) { Text($0.label).tag(Effort?.some($0)) }
                    }
                    Picker("Context length", selection: Binding(
                        get: { settings.v.modelProfiles[m.name]?.numCtx },
                        set: { update(m.name) { $0.numCtx = $1 } ($0) })) {
                        Text("Default").tag(Int?.none)
                        ForEach([8192, 16384, 32768, 49152, 65536, 131_072], id: \.self) { Text("\($0.formatted())").tag(Int?.some($0)) }
                    }
                } header: {
                    Text(ModelNames.display(m.name)).font(.system(size: 12)).help(m.name)
                } footer: {
                    if m.id == models.installed.last?.id {
                        Text("Hold small or untested models to a lower autonomy than the session asks for. The stricter of the two always wins.")
                            .font(.caption)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Returns a setter that applies `change` to the model's profile and drops the profile when it becomes empty.
    private func update<T>(_ model: String, _ change: @escaping (inout ModelProfile, T) -> Void) -> (T) -> Void {
        { value in
            var p = AppSettings.shared.v.modelProfiles[model] ?? ModelProfile()
            change(&p, value)
            AppSettings.shared.v.modelProfiles[model] = (p == ModelProfile()) ? nil : p
        }
    }
}
