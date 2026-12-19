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
            RemoteControl.shared.start()
            // Look for a newer release now and then every few hours (at most one real check a day).
            while !Task.isCancelled {
                await Updater.shared.checkIfDue()
                try? await Task.sleep(nanoseconds: 6 * 3600 * 1_000_000_000)
            }
        }
        .onChange(of: settings.v) { settings.save() }
        .onChange(of: ModelStore.shared.installed) { AppBoot.applyDefaults() }
    }
}

// MARK: - Sidebar

/// Order of the session list.
enum SessionSort: String, CaseIterable, Identifiable {
    case activity, created, title
    var id: String { rawValue }
    var label: String {
        switch self {
        case .activity: return "Last activity"
        case .created: return "Date created"
        case .title: return "Title"
        }
    }

    /// Sessions in this order, cut into titled groups (date buckets for the two date orders).
    @MainActor func groups(_ sessions: [Session], reversed: Bool, now: Date = Date()) -> [(title: String, sessions: [Session])] {
        var sorted: [Session]
        switch self {
        case .activity: sorted = sessions.sorted { $0.updatedAt > $1.updatedAt }
        case .created: sorted = sessions.sorted { $0.createdAt > $1.createdAt }
        case .title: sorted = sessions.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        }
        if reversed { sorted.reverse() }
        guard self != .title else { return [("Sessions", sorted)] }
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        func bucket(_ s: Session) -> String {
            let date = self == .activity ? s.updatedAt : s.createdAt
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: today).day ?? 0
            if days <= 0 { return "Today" }
            if days == 1 { return "Yesterday" }
            if days <= 7 { return "Previous 7 days" }
            if days <= 30 { return "Previous 30 days" }
            return "Older"
        }
        var out: [(title: String, sessions: [Session])] = []
        for s in sorted {
            let b = bucket(s)
            if out.last?.title == b { out[out.count - 1].sessions.append(s) } else { out.append((b, [s])) }
        }
        return out
    }
}

struct SidebarView: View {
    @Environment(\.openWindow) private var openWindow
    @State private var renaming: Session?
    @State private var renameText = ""
    @State private var editingProject: Project?
    @AppStorage("sessionSort") private var sortRaw = SessionSort.activity.rawValue
    @AppStorage("sessionSortReversed") private var sortReversed = false
    private var sort: SessionSort { SessionSort(rawValue: sortRaw) ?? .activity }
    private var store: SessionStore { SessionStore.shared }
    private var models: ModelStore { ModelStore.shared }

    var body: some View {
        @Bindable var store = SessionStore.shared
        List(selection: $store.selectedID) {
            ForEach(projects.sorted) { project in
                Section {
                    ForEach(sort.groups(store.sessions.filter { $0.projectID == project.id }, reversed: sortReversed).flatMap(\.sessions)) { sessionRow($0) }
                } header: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder").font(.caption2)
                        Text(project.name).lineLimit(1)
                        Spacer()
                        Button { store.newSession(in: project) } label: { Image(systemName: "plus") }
                            .buttonStyle(.plain)
                            .help("New session in \(project.name)")
                    }
                    .contextMenu { Button("Edit project…") { editingProject = project } }
                }
            }
            ForEach(sort.groups(store.sessions.filter { $0.project == nil }, reversed: sortReversed), id: \.title) { group in
                Section(group.title) {
                    ForEach(group.sessions) { sessionRow($0) }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: store.selectedID) { store.selected?.unread = false }
        .safeAreaInset(edge: .top, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    store.newSessionLikeSelected()
                } label: {
                    Label("New session", systemImage: "square.and.pencil")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
                .help("New session (⌘N), in the project of the selected one")
                sortMenu
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 6)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .sheet(item: $editingProject) { ProjectEditor(project: $0) }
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

    private var projects: ProjectStore { ProjectStore.shared }

    private func sessionRow(_ session: Session) -> some View {
        SessionRow(session: session)
            .tag(session.id)
            .contextMenu {
                Button("Rename…") { renameText = session.title; renaming = session }
                if session.isBusy { Button("Stop") { session.stop() } }
                if !projects.projects.isEmpty {
                    Menu("Move to project") {
                        Button("None") { session.move(to: nil) }
                        ForEach(projects.sorted) { p in Button(p.name) { session.move(to: p) } }
                    }
                }
                Divider()
                Button("Delete", role: .destructive) { store.delete(session) }
            }
    }

    private var sortMenu: some View {
        Menu {
            Picker("Sort by", selection: $sortRaw) {
                ForEach(SessionSort.allCases) { Text($0.label).tag($0.rawValue) }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle(sort == .title ? "Z to A" : "Oldest first", isOn: $sortReversed)
            Divider()
            Button("New project…") { editingProject = Project() }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 12))
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
        .help("Sort sessions: \(sort.label)\(sortReversed ? ", reversed" : "")")
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 2) {
            UpdateBanner()
            RemoteIndicator()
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
            if session.messages.isEmpty { return session.model.isEmpty ? "No model" : ModelNames.display(session.model) }
            return session.updatedAt.formatted(.relative(presentation: .named))
        }
    }
}

// MARK: - Session detail

struct SessionView: View {
    @Bindable var session: Session
    /// Width of the side pane, shared by all sessions.
    @AppStorage("workspacePaneWidth") private var paneWidth: Double = 520
    @State private var dragStart: Double?

    // Plain SwiftUI columns in one hosting view (no HSplitView): every pane gets the same safe area
    // and geometry, so what is drawn is exactly where clicks land.
    static let chatMin: CGFloat = 400
    static let paneMin: CGFloat = 300

    var body: some View {
        GeometryReader { geo in
            let tabs = session.openTabs
            let room = geo.size.width - Self.chatMin - 7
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
            }
        }
        .navigationTitle(session.title)
        .navigationSubtitle(session.workingDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                paneToggle(.files, help: "Show the working folder and what the agent made (⇧⌘F)")
                paneToggle(.browser, help: "Show the integrated browser (⇧⌘B)")
                paneToggle(.tasks, help: "Show everything the agent ran, with its output (⇧⌘T)")
                paneToggle(.environment, help: "Show context use, folder, connectors and models (⇧⌘E)")
            }
        }
    }

    private func paneToggle(_ tab: WorkspaceTab, help: String) -> some View {
        Toggle(isOn: Binding(get: { session.isShown(tab) }, set: { session.setShown(tab, $0) })) {
            Label(tab.title, systemImage: tab.symbol)
        }
        .help(help)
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
}
