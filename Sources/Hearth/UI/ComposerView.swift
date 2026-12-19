import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComposerView: View {
    @Bindable var session: Session
    @Environment(\.openWindow) private var openWindow
    @FocusState private var focused: Bool
    @State private var showTools = Automation.flag("--open-tools")
    @State private var dropTargeted = false

    private var models: ModelStore { ModelStore.shared }
    private var settings: AppSettings { AppSettings.shared }
    private var details: ModelDetails? { models.detailsByName[session.model] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if MistralClient.isMistral(session.model) { MistralNoticeLine() }
            if !session.draftImages.isEmpty || !session.draftAttachments.isEmpty { attachments }
            TextField("Ask anything, or describe a task…", text: $session.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .lineLimit(1...10)
                .focused($focused)
                .onSubmit(send)
                .onKeyPress(.return, phases: .down) { press in
                    if press.modifiers.contains(.shift) {
                        session.draft += "\n"
                        return .handled
                    }
                    return .ignored
                }
            // Full labels when they fit; icons and a short model name when the chat column is narrow.
            ViewThatFits(in: .horizontal) {
                controlRow(compact: false)
                controlRow(compact: true)
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 13)
        .padding(.top, 11)
        .padding(.bottom, 8)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(dropTargeted ? Color.accentColor : Color.primary.opacity(focused ? 0.22 : 0.12), lineWidth: dropTargeted ? 2 : 1))
        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
        .onAppear { focused = true }
        // Files and folders dragged from Finder are attached, like with the + button.
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    DispatchQueue.main.async { session.attach([url]) }
                }
            }
            return !providers.isEmpty
        }
    }

    // MARK: Pieces

    private var attachments: some View {
        ScrollView(.horizontal, showsIndicators: false) { attachmentRow }
    }

    private var attachmentRow: some View {
        HStack(spacing: 6) {
            ForEach(session.draftAttachments, id: \.self) { url in
                AttachmentChip(path: Engine.attachmentPath(url)) {
                    session.draftAttachments.removeAll { $0 == url }
                }
            }
            ForEach(Array(session.draftImages.enumerated()), id: \.offset) { index, b64 in
                if let img = ImageUtil.image(base64: b64) {
                    Image(nsImage: img)
                        .resizable().aspectRatio(contentMode: .fill)
                        .frame(width: 52, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(alignment: .topTrailing) {
                            Button { session.draftImages.remove(at: index) } label: {
                                Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .buttonStyle(.plain)
                            .offset(x: 4, y: -4)
                        }
                }
            }
        }
    }

    private func controlRow(compact: Bool) -> some View {
        HStack(spacing: 4) {
            addMenu
            modelMenu(compact: compact)
            if details?.supportsThinking ?? false { effortMenu(compact: compact) }
            permissionMenu(compact: compact)
            toolsButton
            Spacer(minLength: 6)
            if session.contextLimit > 0, session.contextTokens > 0 { contextGauge }
            sendButton
        }
    }

    /// The + button: attach files or folders to the next message.
    private var addMenu: some View {
        Menu {
            Button { pick(folders: false) } label: { Label("Add files…", systemImage: "doc.badge.plus") }
            Button { pick(folders: true) } label: { Label("Add folder…", systemImage: "folder.badge.plus") }
            Divider()
            Button { session.attach([session.workingDirectory]) } label: { Label("Add the working folder", systemImage: "folder") }
            if !session.draftAttachments.isEmpty || !session.draftImages.isEmpty {
                Divider()
                Button("Remove all attachments") { session.draftAttachments = []; session.draftImages = [] }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Add files or folders to the message. Images go to models that can see; other files are handed over as paths the agent can read.")
    }

    /// "Inkling 2 Mini · 3-bit" -> "Inkling 2 Mini" when space is short.
    private func modelLabel(compact: Bool) -> String {
        if session.model.isEmpty { return "Choose model" }
        let name = ModelNames.display(session.model)
        guard compact, let base = name.components(separatedBy: " · ").first, !base.isEmpty else { return name }
        return base
    }

    private func modelMenu(compact: Bool) -> some View {
        Menu {
            if models.offered.isEmpty {
                Text("No models installed")
            }
            ForEach(models.offered.filter { !MistralClient.isMistral($0.name) }) { m in modelButton(m) }
            let cloud = models.offered.filter { MistralClient.isMistral($0.name) }
            if !cloud.isEmpty {
                Divider()
                Section("Mistral · cloud: the conversation is sent to Mistral") {
                    ForEach(cloud) { m in modelButton(m) }
                }
            }
            Divider()
            Button("Manage models…") { openWindow(id: "models") }
        } label: {
            Label(modelLabel(compact: compact), systemImage: MistralClient.isMistral(session.model) ? "icloud" : "cpu")
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help(session.model.isEmpty ? "Model for this session" : "Model: \(ModelNames.display(session.model)) (\(session.model))")
    }

    private func modelButton(_ m: OllamaModel) -> some View {
                Button {
                    session.model = m.name
                    if let e = settings.v.modelProfiles[m.name]?.defaultEffort { session.effort = e }
                    session.touch()
                } label: {
                    let d = models.detailsByName[m.name]
                    let badges = [(d?.supportsTools ?? false) ? "tools" : nil, (d?.supportsThinking ?? false) ? "reasoning" : nil,
                                  (d?.supportsVision ?? false) ? "vision" : nil].compactMap { $0 }.joined(separator: ", ")
                    let shown = ModelNames.display(m.name)
                    Text(MistralClient.isMistral(m.name)
                         ? "\(shown)   cloud\(badges.isEmpty ? "" : " · " + badges)"
                         : OpenAIClient.isRemote(m.name) && !OMLXServer.isMLX(m.name)
                         ? "\(shown)   other server"
                         : "\(shown)   \(m.size.gigabytes)\(OMLXServer.isMLX(m.name) ? " · MLX" : "")\(badges.isEmpty ? "" : " · " + badges)")
                    if m.name == session.model { Image(systemName: "checkmark") }
                }
    }

    private func effortMenu(compact: Bool) -> some View {
        Menu {
            Picker("Reasoning", selection: $session.effort) {
                ForEach(Effort.allCases) { e in Text(e.label).tag(e) }
            }
            .pickerStyle(.inline)
        } label: {
            if compact {
                Image(systemName: session.effort == .off ? "brain" : "brain.fill")
            } else {
                Label(session.effort == .off ? "No reasoning" : "\(session.effort.label)", systemImage: "brain")
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Reasoning effort (\(session.effort.label)): how much the model thinks before answering")
    }

    private func permissionMenu(compact: Bool) -> some View {
        let effective = settings.effectiveMode(session.permissionMode, model: session.model)
        return Menu {
            Picker("Permissions", selection: $session.permissionMode) {
                ForEach(PermissionMode.allCases) { m in
                    Label(m.label, systemImage: m.symbol).tag(m)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Text(session.permissionMode.detail)
            if effective != session.permissionMode {
                Text("Limited to “\(effective.label)” for this model (Settings → Models).")
            }
            if !session.allowedTools.isEmpty {
                Divider()
                Button("Forget “always allow” choices (\(session.allowedTools.count))") { session.allowedTools.removeAll() }
            }
        } label: {
            if compact {
                Image(systemName: effective != session.permissionMode ? "lock" : effective.symbol)
            } else {
                Label(effective.label, systemImage: effective != session.permissionMode ? "lock" : effective.symbol)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Permissions (\(effective.label)): what the agent may do without asking")
    }

    private var toolsButton: some View {
        let supports = details?.supportsTools ?? true
        let count = supports ? ToolRegistry.tools(for: session).count : 0
        return Button { showTools.toggle() } label: {
            Label("\(count)", systemImage: "wrench.and.screwdriver")
                .lineLimit(1)
                .fixedSize()
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .help("Tools available to the agent in this session")
        .popover(isPresented: $showTools, arrowEdge: .top) {
            ToolPicker(session: session, modelSupportsTools: supports)
        }
    }

    private var contextGauge: some View {
        let fraction = min(1, Double(session.contextTokens) / Double(max(session.contextLimit, 1)))
        return ZStack {
            Circle().stroke(Color.primary.opacity(0.12), lineWidth: 2.5)
            Circle().trim(from: 0, to: fraction)
                .stroke(fraction > 0.8 ? Color.orange : Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 15, height: 15)
        .padding(.trailing, 4)
        .help("Context: \(session.contextTokens.formatted()) of \(session.contextLimit.formatted()) tokens. Older turns are compacted automatically.")
    }

    @ViewBuilder private var sendButton: some View {
        if session.isBusy {
            Button { session.stop() } label: {
                Image(systemName: "stop.circle.fill").font(.system(size: 24))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .help("Stop (⌘.)")
        } else {
            Button(action: send) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 24))
            }
            .buttonStyle(.plain)
            .foregroundStyle(canSend ? Color.accentColor : Color.primary.opacity(0.2))
            .disabled(!canSend)
            .help("Send (Return)")
        }
    }

    private var canSend: Bool {
        !session.model.isEmpty && (!session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                   || !session.draftImages.isEmpty || !session.draftAttachments.isEmpty)
    }

    private func send() {
        guard canSend, !session.isBusy else { return }
        let text = session.draft
        let images = session.draftImages
        let files = session.draftAttachments
        session.draft = ""
        session.draftImages = []
        session.draftAttachments = []
        session.send(text, images: images, attachments: files)
    }

    private func pick(folders: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !folders
        panel.canChooseDirectories = folders
        panel.allowsMultipleSelection = true
        panel.directoryURL = session.workingDirectory
        panel.prompt = "Add"
        panel.message = folders ? "Folders to hand to the agent with the next message." : "Files to hand to the agent with the next message."
        if panel.runModal() == .OK { session.attach(panel.urls) }
    }
}

// MARK: - Tool picker

private struct ToolPicker: View {
    @Bindable var session: Session
    let modelSupportsTools: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Tools for this session").font(.headline).padding(.bottom, 2)
            Text(modelSupportsTools
                 ? "Fewer tools make small models more reliable. Turn off what the task does not need."
                 : "The selected model does not support tool calling; it will only chat.")
                .font(.caption).foregroundStyle(modelSupportsTools ? Color.secondary : Color.orange)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 8)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(ToolGroup.allCases) { group in
                        GroupRow(session: session, group: group)
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 340, height: 420)
    }
}

private struct GroupRow: View {
    @Bindable var session: Session
    let group: ToolGroup
    @State private var expanded = false

    var body: some View {
        let tools = ToolRegistry.tools(in: group)
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button { expanded.toggle() } label: {
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 12)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                Image(systemName: group.symbol).frame(width: 18).foregroundStyle(.secondary)
                Text(group.label)
                Text("\(tools.count)").font(.caption).foregroundStyle(.tertiary)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { session.enabledGroups.contains(group) },
                    set: { on in
                        if on { session.enabledGroups.insert(group) } else { session.enabledGroups.remove(group) }
                        session.touch()
                    }))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini)
            }
            .padding(.vertical, 3)
            if expanded {
                ForEach(tools, id: \.name) { tool in
                    Toggle(isOn: Binding(
                        get: { !session.disabledTools.contains(tool.name) },
                        set: { on in
                            if on { session.disabledTools.remove(tool.name) } else { session.disabledTools.insert(tool.name) }
                            session.touch()
                        })) {
                        Text(tool.name).font(.system(size: 11.5, design: .monospaced))
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!session.enabledGroups.contains(group))
                    .help(tool.summary)
                    .padding(.leading, 40)
                }
            }
        }
    }
}
