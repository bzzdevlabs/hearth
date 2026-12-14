import AppKit
import SwiftUI

struct RootView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    private var store: SessionStore { SessionStore.shared }
    private var settings: AppSettings { AppSettings.shared }

    var body: some View {
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 248, max: 340)
        } detail: {
            if let session = store.selected {
                SessionView(session: session)
                    .id(session.id)
            } else {
                Text("No session").foregroundStyle(.secondary)
            }
        }
        .task {
            await AppBoot.run()
            await Automation.run(openWindow: openWindow, openSettings: openSettings)
        }
        .onChange(of: settings.v) { settings.save() }
        .onChange(of: ModelStore.shared.installed) { AppBoot.applyDefaults() }
    }
}

// MARK: - Sidebar

struct SidebarView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var renaming: Session?
    @State private var renameText = ""
    private var store: SessionStore { SessionStore.shared }
    private var models: ModelStore { ModelStore.shared }

    var body: some View {
        @Bindable var store = SessionStore.shared
        List(selection: $store.selectedID) {
            Section("Sessions") {
                ForEach(store.sessions) { session in
                    SessionRow(session: session)
                        .tag(session.id)
                        .contextMenu {
                            Button("Rename…") { renameText = session.title; renaming = session }
                            if session.isBusy { Button("Stop") { session.stop() } }
                            Divider()
                            Button("Delete", role: .destructive) { store.delete(session) }
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: store.selectedID) { store.selected?.unread = false }
        .safeAreaInset(edge: .top, spacing: 0) {
            Button {
                store.newSession()
            } label: {
                Label("New session", systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 8)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
            .help("New session (⌘N)")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .alert("Rename session", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Title", text: $renameText)
            Button("Rename") {
                if let s = renaming, !renameText.trimmingCharacters(in: .whitespaces).isEmpty {
                    s.title = renameText.trimmingCharacters(in: .whitespaces)
                    s.titleIsAuto = false
                    s.touch()
                }
                renaming = nil
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            Divider()
            Button { openWindow(id: "models") } label: {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox")
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Models")
                        Text(modelSubtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    if models.pulls.values.contains(where: \.isActive) {
                        ProgressView().controlSize(.small)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.top, 8)

            SettingsLink {
                Label("Settings", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private var modelSubtitle: String {
        let loaded = models.running.count
        let summary = "\(models.installed.count) installed" + (loaded > 0 ? " · \(loaded) loaded" : "")
        // Models of the MLX server are usable even when Ollama is not there.
        if !models.installed.isEmpty { return summary }
        switch models.serverState {
        case .none: return "Starting model servers…"
        case .missing: return "Ollama not installed"
        case .failed: return "Ollama not reachable"
        case .running: return summary
        }
    }
}

private struct SessionRow: View {
    let session: Session

    var body: some View {
        HStack(spacing: 8) {
            indicator.frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.title).lineLimit(1)
                Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private var indicator: some View {
        switch session.state {
        case .running:
            ProgressView().controlSize(.small).scaleEffect(0.7)
        case .waitingApproval:
            Image(systemName: "hand.raised.fill").font(.caption).foregroundStyle(.orange)
        case .idle:
            if session.errorText != nil {
                Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.red)
            } else if session.unread {
                Circle().fill(Color.accentColor).frame(width: 7, height: 7)
            } else {
                Image(systemName: "bubble.left").font(.caption).foregroundStyle(.tertiary)
            }
        }
    }

    private var subtitle: String {
        switch session.state {
        case .running: return session.statusText.isEmpty ? "Working…" : session.statusText
        case .waitingApproval: return "Needs your approval"
        case .idle:
            if session.messages.isEmpty { return session.model.isEmpty ? "No model" : session.model }
            return session.updatedAt.formatted(.relative(presentation: .named))
        }
    }
}

// MARK: - Session detail

struct SessionView: View {
    @Bindable var session: Session
    /// Width of the workspace pane (artifacts / browser), shared by all sessions.
    @AppStorage("workspacePaneWidth") private var paneWidth: Double = 520
    @State private var dragStart: Double?

    // Plain SwiftUI columns in one hosting view (no HSplitView): every pane gets the same safe area
    // and geometry, so what is drawn is exactly where clicks land.
    static let chatMin: CGFloat = 400
    static let paneMin: CGFloat = 320
    static let inspectorWidth: CGFloat = 270

    var body: some View {
        GeometryReader { geo in
            let total = geo.size.width
            let wantsPane = session.showArtifacts || session.showBrowser
            // Tasks get their own column when it fits, otherwise they become a tab of the pane.
            let inspectorColumn = session.showInspector
                && (!wantsPane || total >= Self.chatMin + Self.paneMin + Self.inspectorWidth)
            let tabs = workspaceTabs(foldTasks: session.showInspector && !inspectorColumn)
            let room = total - (inspectorColumn ? Self.inspectorWidth + 1 : 0) - Self.chatMin - 7
            let paneW = max(min(CGFloat(paneWidth), room), min(Self.paneMin, max(room, 260)))
            HStack(spacing: 0) {
                ChatView(session: session)
                    .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                if !tabs.isEmpty {
                    resizeHandle(current: paneW, limit: max(room, Self.paneMin))
                    WorkspacePane(session: session, tabs: tabs)
                        .frame(width: paneW)
                        .frame(maxHeight: .infinity)
                }
                if inspectorColumn {
                    Divider()
                    InspectorView(session: session)
                        .frame(width: Self.inspectorWidth)
                        .frame(maxHeight: .infinity)
                }
            }
        }
        .onChange(of: session.showBrowser) { _, on in if on { session.workspaceTab = .browser } }
        .onChange(of: session.showArtifacts) { _, on in if on { session.workspaceTab = .files } }
        .navigationTitle(session.title)
        .navigationSubtitle(session.workingDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { chooseFolder() } label: { Label("Working folder", systemImage: "folder") }
                    .help("Working folder: \(session.workingDirectory.path)")
                Toggle(isOn: $session.showArtifacts) { Label("Artifacts", systemImage: "doc.richtext") }
                    .help("Show files and widgets the agent produced in this session")
                Toggle(isOn: $session.showBrowser) { Label("Browser", systemImage: "safari") }
                    .help("Show the integrated browser (⇧⌘B)")
                Toggle(isOn: $session.showInspector) { Label("Tasks", systemImage: "checklist") }
                    .help("Show tasks and activity (⇧⌘T)")
            }
        }
    }

    private func workspaceTabs(foldTasks: Bool) -> [WorkspaceTab] {
        var tabs: [WorkspaceTab] = []
        if session.showArtifacts { tabs.append(.files) }
        if session.showBrowser { tabs.append(.browser) }
        if foldTasks { tabs.append(.tasks) }
        return tabs
    }

    /// A 7 pt wide strip with a hairline in the middle; dragging it resizes the pane.
    private func resizeHandle(current: CGFloat, limit: CGFloat) -> some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .frame(width: 7)
            .frame(maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { v in
                        let start = dragStart ?? Double(current)
                        if dragStart == nil { dragStart = start }
                        paneWidth = min(Double(limit), max(Double(Self.paneMin), start - Double(v.translation.width)))
                    }
                    .onEnded { _ in dragStart = nil }
            )
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = session.workingDirectory
        panel.prompt = "Use Folder"
        panel.message = "The agent reads and writes files relative to this folder."
        if panel.runModal() == .OK, let url = panel.url {
            session.workingDirectory = url
            session.touch()
        }
    }
}
