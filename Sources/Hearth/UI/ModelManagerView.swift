import SwiftUI
import AppKit

// MARK: - Formatting helpers

private enum Fmt {
    static func bytes(_ b: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
    static func gb(_ g: Double) -> String {
        g >= 100 ? String(format: "%.0f GB", g) : (g.rounded() == g ? String(format: "%.0f GB", g) : String(format: "%.1f GB", g))
    }
    static func context(_ n: Int) -> String {
        if n >= 1_000_000 { return "\(n / 1_000_000)M ctx" }
        if n >= 1024 { return "\(n / 1024)K ctx" }
        return "\(n) ctx"
    }
    static func eta(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        if s >= 3600 { return "\(s / 3600)h \((s % 3600) / 60)m left" }
        if s >= 60 { return "\(s / 60)m \(s % 60)s left" }
        return "\(s)s left"
    }
}

// MARK: - Small components

private struct Badge: View {
    var text: String
    var symbol: String? = nil
    var tint: Color? = nil

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.caption2.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .foregroundStyle(tint ?? .secondary)
        .background(Capsule().fill((tint ?? Color.secondary).opacity(0.14)))
        .fixedSize()
    }
}

private struct CapabilityBadges: View {
    var tools: Bool
    var reasoning: Bool
    var vision: Bool

    var body: some View {
        HStack(spacing: 4) {
            if tools { Badge(text: "Tools", symbol: "wrench.and.screwdriver") }
            if reasoning { Badge(text: "Reasoning", symbol: "brain") }
            if vision { Badge(text: "Vision", symbol: "eye") }
        }
    }
}

private struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 0) { content }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
    }
}

private struct SectionHeader: View {
    var title: String
    var subtitle: String? = nil
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title).font(.headline)
            if let subtitle { Text(subtitle).font(.caption).foregroundStyle(.secondary) }
        }
    }
}

/// Progress UI for an active (or failed) pull. Fixed height so rows do not jump as numbers change.
private struct PullProgressView: View {
    var state: PullState
    var onCancel: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 3) {
            HStack(spacing: 6) {
                if state.total > 0 {
                    ProgressView(value: state.fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Cancel download (partial layers resume next time)")
            }
            Text(detail)
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var detail: String {
        guard state.total > 0 else { return state.status.isEmpty ? "Starting…" : state.status }
        var parts = [String(format: "%3.0f%%", state.fraction * 100)]
        if state.bytesPerSecond > 1 {
            parts.append(String(format: "%.1f MB/s", state.bytesPerSecond / 1_000_000))
            let remaining = Double(state.total - state.completed)
            if remaining > 0 { parts.append(Fmt.eta(remaining / state.bytesPerSecond)) }
        } else {
            parts.append(state.status)
        }
        return parts.joined(separator: " · ")
    }
}

private struct PullErrorView: View {
    var message: String
    var onRetry: () -> Void
    var onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                Button("Dismiss", action: onDismiss)
                Button("Retry", action: onRetry)
            }
            .controlSize(.small)
        }
    }
}

// MARK: - View

struct ModelManagerView: View {
    init() {}

    @State private var freeDiskBytes: Int64?
    @State private var pendingDelete: String?
    @State private var pendingTrust: String?
    @State private var customTag = ""
    @State private var refreshing = false
    @State private var renaming: String?
    @State private var aliasDraft = ""

    private var store: ModelStore { .shared }

    private static let roleOrder: [CatalogModel.Role] = [.main, .coding, .mid, .small, .experimental]
    private static let catalogTags = Set(ModelCatalog.entries.map(\.tag))

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                header
                if let err = store.lastError { errorBanner(err) }
                downloadsSection
                installedSection
                MistralModelsSection()
                recommendedSection
                addByNameSection
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 600, minHeight: 480)
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            updateDisk()
            await store.bootstrap()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                await store.refreshRunning()
                updateDisk()
            }
        }
        .alert("Rename model", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $aliasDraft)
            Button("Rename") { if let tag = renaming { setAlias(aliasDraft, for: tag) }; renaming = nil }
            Button("Use default name") { if let tag = renaming { setAlias("", for: tag) }; renaming = nil }
            Button("Cancel", role: .cancel) { renaming = nil }
        } message: {
            Text("Only the name shown in Hearth changes. The model itself and its id stay as they are.")
        }
        .confirmationDialog(
            "Delete \(pendingDelete.map { ModelNames.display($0) } ?? "")?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) {
                if let name = pendingDelete {
                    Task { await store.delete(name); updateDisk() }
                }
                pendingDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("This removes the model from disk. You can download it again later.")
        }
        .confirmationDialog(
            "Let \(pendingTrust.map(OpenAIClient.modelID) ?? "") run its own code?",
            isPresented: Binding(get: { pendingTrust != nil }, set: { if !$0 { pendingTrust = nil } }),
            titleVisibility: .visible
        ) {
            Button("Allow") {
                if let name = pendingTrust { Task { await store.trustMLXCode(name) } }
                pendingTrust = nil
            }
            Button("Cancel", role: .cancel) { pendingTrust = nil }
        } message: {
            Text("This model's folder contains Python files (its tokenizer and chat format) that the MLX server must run to load it. They run with your user's rights, like any program. Allow this only for a model downloaded from a publisher you trust.")
        }
    }

    // MARK: Header

    private var header: some View {
        Card {
            HStack(alignment: .center, spacing: 16) {
                serverStatus
                Spacer(minLength: 8)
                stat("memorychip", "Memory", Fmt.gb(ModelCatalog.machineMemoryGB))
                stat("internaldrive", "Free disk", freeDiskBytes.map(Fmt.bytes) ?? "—")
                Button {
                    Task {
                        refreshing = true
                        updateDisk()
                        if case .running = store.serverState { await store.refresh() } else { await store.bootstrap() }
                        refreshing = false
                    }
                } label: {
                    if refreshing { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                }
                .frame(width: 22, height: 22)
                .help("Refresh installed and loaded models")
                .disabled(refreshing)
            }
            .padding(12)
        }
    }

    /// One line for the built-in MLX server, shown under Ollama's status.
    @ViewBuilder private var mlxStatus: some View {
        switch store.mlxState {
        case .running:
            Label("MLX server running", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.caption.weight(.medium))
        case .missing:
            HStack(spacing: 4) {
                Label("MLX server not installed:", systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                Text("brew install jundot/omlx/omlx").font(.caption.monospaced()).textSelection(.enabled)
            }
        case .stopped:
            Label("MLX server idle (no MLX model yet)", systemImage: "moon.zzz").font(.caption).foregroundStyle(.secondary)
        case .failed(let message):
            HStack(spacing: 6) {
                Label("MLX server failed: \(message)", systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red).font(.caption).lineLimit(2)
                Button("Retry") { Task { await store.startMLX(force: true); await store.refresh() } }.controlSize(.small)
            }
        case nil:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Starting MLX server…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var serverStatus: some View {
        VStack(alignment: .leading, spacing: 4) {
            ollamaStatus
            mlxStatus
        }
    }

    @ViewBuilder private var ollamaStatus: some View {
        switch store.serverState {
        case nil:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Starting Ollama…").foregroundStyle(.secondary)
            }
        case .running(let version):
            VStack(alignment: .leading, spacing: 1) {
                Label("Ollama running", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .font(.subheadline.weight(.medium))
                Text("Version \(version)").font(.caption).foregroundStyle(.secondary)
            }
        case .missing:
            VStack(alignment: .leading, spacing: 2) {
                Label("Ollama is not installed", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.subheadline.weight(.medium))
                HStack(spacing: 4) {
                    Text("Install with").font(.caption).foregroundStyle(.secondary)
                    Text("brew install ollama").font(.caption.monospaced()).textSelection(.enabled)
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 3) {
                Label("Ollama failed to start", systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .font(.subheadline.weight(.medium))
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                Button("Retry") { Task { await store.bootstrap() } }.controlSize(.small)
            }
        }
    }

    private func stat(_ symbol: String, _ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.subheadline.monospacedDigit().weight(.medium))
        }
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.callout).textSelection(.enabled)
            Spacer(minLength: 0)
            Button { store.lastError = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }

    // MARK: Installed

    private var installedSection: some View {
        // Mistral's cloud models have their own group (MistralModelsSection): nothing of them is on this Mac.
        let local = store.installed.filter { !MistralClient.isMistral($0.name) }
        return VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Installed", subtitle: local.isEmpty ? nil : "\(local.count) model\(local.count == 1 ? "" : "s")")
            Card {
                if local.isEmpty {
                    Text(store.serverState == nil ? "Loading…" : "No models installed yet. Download one below.")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(12)
                } else {
                    ForEach(Array(local.enumerated()), id: \.element.id) { i, m in
                        if i > 0 { Divider() }
                        installedRow(m)
                    }
                }
            }
        }
    }

    /// An empty or blank name clears the alias.
    private func setAlias(_ alias: String, for tag: String) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        AppSettings.shared.v.modelAliases[tag] = trimmed.isEmpty ? nil : trimmed
    }

    private func installedRow(_ m: OllamaModel) -> some View {
        let d = store.detailsByName[m.name]
        let loaded = store.running.first { $0.name == m.name }
        let params = d?.parameterSize.nonEmpty ?? m.parameterSize
        let quant = d?.quantization.nonEmpty ?? m.quantization
        let ctx = d?.contextLength ?? m.contextLength
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(ModelNames.display(m.name)).font(.body.weight(.semibold)).textSelection(.enabled).help(m.name)
                    if OMLXServer.isMLX(m.name) {
                        Text("MLX").font(.caption2.weight(.semibold))
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                    }
                    if let loaded {
                        Badge(text: "Loaded · \(Fmt.bytes(loaded.size))", symbol: "memorychip", tint: .green)
                    }
                }
                // The raw id stays visible here: it is what a command line, a script or another tool calls the model.
                Text(OpenAIClient.modelID(m.name)).font(.caption.monospaced()).foregroundStyle(.tertiary).textSelection(.enabled)
                HStack(spacing: 6) {
                    Text([Fmt.bytes(m.size), params, quant, ctx.map(Fmt.context)]
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    if let d {
                        CapabilityBadges(tools: d.supportsTools, reasoning: d.supportsThinking, vision: d.supportsVision)
                    }
                }
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if loaded != nil {
                    Button("Unload") { Task { await store.unload(m.name) } }
                        .help("Free this model's memory now")
                }
                if OMLXServer.isMLX(m.name), store.mlxNeedsTrust.contains(OpenAIClient.modelID(m.name)) {
                    Button("Allow its code…") { pendingTrust = m.name }
                        .help("This model ships its own tokenizer code and cannot load until you allow it to run")
                }
                Button("Delete", role: .destructive) { pendingDelete = m.name }
            }
            .controlSize(.small)
        }
        .contextMenu {
            Button("Rename…") { aliasDraft = AppSettings.shared.v.modelAliases[m.name] ?? ModelNames.derived(m.name); renaming = m.name }
            if AppSettings.shared.v.modelAliases[m.name] != nil {
                Button("Use default name") { setAlias("", for: m.name) }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    // MARK: Recommended

    private var recommendedSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader(title: "Recommended for this Mac", subtitle: "\(Fmt.gb(ModelCatalog.machineMemoryGB)) unified memory")
            ForEach(Self.roleOrder, id: \.rawValue) { role in
                let entries = ModelCatalog.entries.filter { $0.role == role }
                if !entries.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(role.rawValue.uppercased())
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .padding(.leading, 2)
                        Card {
                            ForEach(Array(entries.enumerated()), id: \.element.id) { i, e in
                                if i > 0 { Divider() }
                                catalogRow(e)
                            }
                        }
                    }
                }
            }
        }
    }

    private func catalogRow(_ e: CatalogModel) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(e.name).font(.body.weight(.semibold))
                    if e.recommended {
                        Image(systemName: "star.fill").font(.caption).foregroundStyle(.yellow).help("Recommended")
                    }
                    fitBadge(e.sizeGB)
                }
                Text(e.repo ?? e.tag).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                HStack(spacing: 6) {
                    Text("\(Fmt.gb(e.sizeGB)) · \(e.params) · \(e.quant) · \(Fmt.context(e.context))")
                        .font(.caption).foregroundStyle(.secondary)
                    CapabilityBadges(tools: e.tools, reasoning: e.thinking, vision: e.vision)
                }
                Text(e.note).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            downloadCell(tag: e.tag, sizeGB: e.sizeGB)
                .frame(width: 200, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder private func fitBadge(_ sizeGB: Double) -> some View {
        switch ModelCatalog.fit(sizeGB: sizeGB) {
        case .comfortable: Badge(text: "Fits well", tint: .green)
        case .tight: Badge(text: "Tight", tint: .orange)
        case .tooLarge: Badge(text: "Too large", tint: .red)
        }
    }

    /// One action per model: Download → progress → Installed.
    @ViewBuilder private func downloadCell(tag: String, sizeGB: Double?) -> some View {
        if let pull = store.pulls[tag], pull.isActive {
            PullProgressView(state: pull) { store.cancelPull(tag) }
        } else if let pull = store.pulls[tag], let err = pull.error {
            PullErrorView(message: err, onRetry: { store.startPull(tag) }, onDismiss: { store.dismissPull(tag) })
        } else if store.isInstalled(tag) {
            Label("Installed", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.subheadline)
        } else {
            VStack(alignment: .trailing, spacing: 3) {
                Button {
                    store.startPull(tag)
                } label: {
                    Label(sizeGB.map { "Download · \(Fmt.gb($0))" } ?? "Download", systemImage: "arrow.down.circle")
                }
                .controlSize(.small)
                if let sizeGB, let free = freeDiskBytes, Double(free) / 1_073_741_824 < sizeGB + 5 {
                    Label("Only \(Fmt.bytes(free)) free", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(.orange)
                        .help("Free disk space is less than the model size plus 5 GB.")
                }
            }
        }
    }

    // MARK: Active downloads (always at the top, whatever section started them)

    private var activeTags: [String] {
        store.pulls.filter { $0.value.isActive }.keys.sorted()
    }

    @ViewBuilder private var downloadsSection: some View {
        if !activeTags.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "Downloading", subtitle: nil)
                Card {
                    ForEach(Array(activeTags.enumerated()), id: \.element) { index, tag in
                        if index > 0 { Divider() }
                        HStack(alignment: .top, spacing: 12) {
                            Text(tag).font(.callout.monospaced()).textSelection(.enabled)
                            Spacer(minLength: 0)
                            downloadCell(tag: tag, sizeGB: nil)
                                .frame(width: 200, alignment: .trailing)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                    }
                }
            }
        }
    }

    // MARK: Add by name

    private var extraTags: [String] {
        store.pulls.keys.filter { !Self.catalogTags.contains($0) }.sorted()
    }

    private var addByNameSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "Add by name", subtitle: "Any Ollama tag or hf.co/user/repo:quant")
            Card {
                HStack(spacing: 8) {
                    TextField("e.g. llama3.2:3b or hf.co/user/repo:Q4_K_M", text: $customTag)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                        .autocorrectionDisabled()
                        .onSubmit(startCustom)
                    Button {
                        startCustom()
                    } label: {
                        Label("Download", systemImage: "arrow.down.circle")
                    }
                    .disabled(!canStartCustom)
                }
                .padding(12)
                ForEach(extraTags, id: \.self) { tag in
                    Divider()
                    HStack(alignment: .top, spacing: 12) {
                        Text(tag).font(.callout.monospaced()).textSelection(.enabled)
                        Spacer(minLength: 0)
                        downloadCell(tag: tag, sizeGB: nil)
                            .frame(width: 200, alignment: .trailing)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                }
            }
        }
    }

    private var trimmedCustom: String { customTag.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canStartCustom: Bool {
        !trimmedCustom.isEmpty && store.pulls[trimmedCustom]?.isActive != true
    }

    private func startCustom() {
        guard canStartCustom else { return }
        let tag = trimmedCustom
        customTag = ""
        if store.isInstalled(tag) { store.lastError = "\(tag) is already installed."; return }
        store.startPull(tag)
    }

    // MARK: Disk

    private func updateDisk() {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        let v = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        freeDiskBytes = v?.volumeAvailableCapacityForImportantUsage
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
