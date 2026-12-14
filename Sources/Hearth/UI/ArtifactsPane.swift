import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Tabs of the right-hand workspace pane.
enum WorkspaceTab: String, Hashable {
    case files, browser, tasks
}

// MARK: - Artifact index

/// Something the agent produced in the session: a file it wrote or edited, or a widget.
struct ArtifactRef: Identifiable, Equatable {
    enum Kind: Equatable { case file, widget }
    /// Absolute path for files, "widget:<message>-<index>" for widgets.
    let id: String
    let kind: Kind
    var title: String
    var url: URL?
    var widget: WidgetPayload?
    /// Changes whenever a later call touches the same file, so the preview reloads.
    var version: String
    var created: Bool
}

@MainActor
enum ArtifactIndex {
    private static var cache: [UUID: (key: String, items: [ArtifactRef])] = [:]

    static func id(forFile raw: String, in session: Session) -> String {
        FileChange.resolve(raw, in: session.workingDirectory).path
    }

    static func widgetID(message: UUID, index: Int) -> String { "widget:\(message.uuidString)-\(index)" }

    /// Artifacts in order of first appearance. Cached per session on the message count and the live
    /// message's call states, so reading it on every streamed token costs almost nothing.
    static func items(for session: Session) -> [ArtifactRef] {
        let live = session.live
        let liveKey = live.map { m in m.id.uuidString + m.toolCalls.map { "\($0.status.rawValue)\($0.finishedAt?.timeIntervalSince1970 ?? 0)" }.joined() } ?? ""
        let key = "\(session.messages.count)|\(session.messages.last?.id.uuidString ?? "")|\(liveKey)|\(session.workingDirectory.path)"
        if let c = cache[session.id], c.key == key { return c.items }
        var out: [ArtifactRef] = []
        var index: [String: Int] = [:]
        func visit(_ m: ChatMessage) {
            guard m.role == .assistant else { return }
            for (i, c) in m.toolCalls.enumerated() {
                if let change = FileChange(c) {
                    let url = FileChange.resolve(change.rawPath, in: session.workingDirectory)
                    let version = "\(m.id.uuidString)-\(i)-\(c.finishedAt?.timeIntervalSince1970 ?? 0)"
                    if let k = index[url.path] {
                        out[k].version = version
                    } else {
                        index[url.path] = out.count
                        out.append(ArtifactRef(id: url.path, kind: .file, title: url.lastPathComponent, url: url,
                                               version: version, created: change.created))
                    }
                } else if let w = c.widget {
                    let id = widgetID(message: m.id, index: i)
                    out.append(ArtifactRef(id: id, kind: .widget, title: w.title.isEmpty ? "Widget" : w.title,
                                           widget: w, version: id, created: true))
                }
            }
        }
        session.messages.forEach(visit)
        if let live { visit(live) }
        cache[session.id] = (key, out)
        return out
    }
}

extension Session {
    /// Show an artifact in the side pane.
    func openArtifact(_ id: String) {
        artifactSelection = id
        showArtifacts = true
        workspaceTab = .files
    }
}

// MARK: - Workspace pane

/// The right-hand pane: artifacts, browser and (when the window is too narrow for its own column)
/// tasks, as tabs of one column.
struct WorkspacePane: View {
    @Bindable var session: Session
    let tabs: [WorkspaceTab]

    private var active: WorkspaceTab {
        tabs.contains(session.workspaceTab) ? session.workspaceTab : (tabs.first ?? .files)
    }

    var body: some View {
        VStack(spacing: 0) {
            if tabs.count > 1 {
                tabBar
                Divider()
            }
            switch active {
            case .files: ArtifactsPane(session: session)
            case .browser: BrowserPane(controller: session.browser)
            case .tasks: InspectorView(session: session)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(tabs, id: \.self) { tab in
                HStack(spacing: 5) {
                    Image(systemName: symbol(tab)).font(.caption)
                    Text(title(tab)).font(.callout)
                    Button { close(tab) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .help("Close \(title(tab))")
                }
                .padding(.leading, 9)
                .padding(.trailing, 5)
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(tab == active ? Color.primary.opacity(0.08) : Color.clear))
                .contentShape(Rectangle())
                .onTapGesture { session.workspaceTab = tab }
                .foregroundStyle(tab == active ? .primary : .secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private func title(_ t: WorkspaceTab) -> String {
        switch t {
        case .files: return "Artifacts"
        case .browser: return "Browser"
        case .tasks: return "Tasks"
        }
    }

    private func symbol(_ t: WorkspaceTab) -> String {
        switch t {
        case .files: return "doc.richtext"
        case .browser: return "safari"
        case .tasks: return "checklist"
        }
    }

    private func close(_ t: WorkspaceTab) {
        switch t {
        case .files: session.showArtifacts = false
        case .browser: session.showBrowser = false
        case .tasks: session.showInspector = false
        }
    }
}

// MARK: - Artifacts

struct ArtifactsPane: View {
    @Bindable var session: Session

    var body: some View {
        let items = ArtifactIndex.items(for: session)
        let selected = items.first { $0.id == session.artifactSelection } ?? items.last
        VStack(spacing: 0) {
            if items.isEmpty {
                empty
            } else {
                if items.count > 1 { list(items, selected: selected?.id) ; Divider() }
                if let selected {
                    ArtifactDetail(item: selected, session: session)
                        .id(selected.id)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.richtext")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text("No artifacts yet").font(.headline).foregroundStyle(.secondary)
            Text("Files the agent creates or edits in this session, and the widgets it shows, appear here.")
                .font(.callout)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func list(_ items: [ArtifactRef], selected: String?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(items.reversed()) { item in
                    Button {
                        session.artifactSelection = item.id
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: ArtifactDetail.symbol(item)).font(.caption)
                            Text(item.title).font(.callout).lineLimit(1)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(item.id == selected ? Color.accentColor.opacity(0.14) : Color.primary.opacity(0.04)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(item.id == selected ? .primary : .secondary)
                    .help(item.url?.path ?? item.title)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }
}

/// Header + preview of one artifact.
private struct ArtifactDetail: View {
    let item: ArtifactRef
    let session: Session

    enum Mode: String { case rendered, source }
    @State private var mode: Mode = .rendered
    @State private var content: LoadedFile?
    @State private var copied = false

    static let maxBytes = 400 * 1024

    static func symbol(_ item: ArtifactRef) -> String {
        if item.kind == .widget { return "rectangle.3.group" }
        switch Self.ext(item) {
        case "md", "markdown": return "doc.richtext"
        case "html", "htm": return "globe"
        case "png", "jpg", "jpeg", "gif", "heic", "tiff", "bmp", "webp": return "photo"
        case "swift", "py", "js", "ts", "sh", "c", "h", "rs", "go", "java", "rb", "css", "json", "yaml", "yml", "toml": return "chevron.left.forwardslash.chevron.right"
        default: return "doc.text"
        }
    }

    static func ext(_ item: ArtifactRef) -> String { item.url?.pathExtension.lowercased() ?? "" }

    private var kind: LoadedFile.Kind {
        if item.kind == .widget { return .html }
        switch Self.ext(item) {
        case "md", "markdown", "mdown": return .markdown
        case "html", "htm", "svg": return .html
        case "png", "jpg", "jpeg", "gif", "heic", "tiff", "tif", "bmp", "webp", "ico", "icns": return .image
        default: return .text
        }
    }

    private var renderable: Bool { kind == .markdown || kind == .html }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let note = content?.note {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                    Text(note)
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color.yellow.opacity(0.08))
                Divider()
            }
            preview
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .task(id: item.version) { await load() }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: Self.symbol(item)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.callout.weight(.semibold)).lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(item.url?.path ?? "")
            }
            Spacer(minLength: 6)
            if renderable {
                Picker("", selection: $mode) {
                    Text("Preview").tag(Mode.rendered)
                    Text("Source").tag(Mode.source)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
            }
            HStack(spacing: 2) {
                iconButton(copied ? "checkmark" : "doc.on.doc", help: kind == .image ? "Copy image" : "Copy contents", action: copy)
                if let url = item.url {
                    iconButton("folder", help: "Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                    iconButton("arrow.up.forward.app", help: "Open with the default app") { NSWorkspace.shared.open(url) }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }

    private var subtitle: String {
        if item.kind == .widget { return "Widget" }
        return (item.url?.path ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    @ViewBuilder private var preview: some View {
        if let content {
            if let error = content.error {
                VStack(spacing: 6) {
                    Image(systemName: "doc.questionmark").font(.system(size: 26, weight: .light)).foregroundStyle(.tertiary)
                    Text(error).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding()
            } else if let image = content.image {
                ScrollView([.horizontal, .vertical]) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: max(image.size.width, 1), maxHeight: max(image.size.height, 1))
                        .padding(16)
                }
            } else if mode == .rendered && kind == .markdown {
                ScrollView {
                    MarkdownView(content.text)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 18)
                        .frame(maxWidth: 760, alignment: .leading)
                        .frame(maxWidth: .infinity)
                }
            } else if mode == .rendered && kind == .html {
                IsolatedHTMLView(html: item.kind == .widget ? HTMLSandbox.widgetPage(content.text, scrollable: true) : content.text,
                                 onPrompt: item.kind == .widget ? { session.draft = $0 } : nil)
            } else {
                SourceTextView(text: content.text)
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func copy() {
        let pb = NSPasteboard.general
        pb.clearContents()
        if let image = content?.image {
            pb.writeObjects([image])
        } else if let text = content?.text {
            pb.setString(text, forType: .string)
        }
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    private func load() async {
        if let w = item.widget {
            content = LoadedFile(text: w.html)
            return
        }
        guard let url = item.url else { return }
        let k = kind
        let limit = Self.maxBytes
        content = await Task.detached(priority: .userInitiated) { LoadedFile.read(url, kind: k, maxBytes: limit) }.value
    }
}

struct LoadedFile: Sendable {
    enum Kind: Sendable { case markdown, html, image, text }
    var text = ""
    var imageData: Data?
    var error: String?
    var note: String?

    var image: NSImage? { imageData.flatMap(NSImage.init(data:)) }

    static func read(_ url: URL, kind: Kind, maxBytes: Int) -> LoadedFile {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            return LoadedFile(error: "This file no longer exists at\n\(url.path)")
        }
        let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if kind == .image {
            guard size <= 40 * 1024 * 1024, let data = try? Data(contentsOf: url), NSImage(data: data) != nil else {
                return LoadedFile(error: "This image cannot be shown.")
            }
            return LoadedFile(imageData: data)
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return LoadedFile(error: "This file cannot be read.")
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        if data.prefix(8000).contains(0) {
            return LoadedFile(error: "Binary file (\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))). Open it with its app.")
        }
        // Cut at the last newline so a multi-byte character is never split.
        var text = String(decoding: data, as: UTF8.self)
        var note: String?
        if size > maxBytes {
            if let nl = text.lastIndex(of: "\n") { text = String(text[..<nl]) }
            note = "Showing the first \(maxBytes / 1024) KB of \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))."
        }
        return LoadedFile(text: text, note: note)
    }
}

/// Monospaced text with line numbers; lines are laid out lazily so large files stay cheap.
private struct SourceTextView: View {
    let text: String
    private let lines: [Substring]

    init(text: String) {
        self.text = text
        var l = text.split(separator: "\n", omittingEmptySubsequences: false)
        if l.count > 1, l.last?.isEmpty == true { l.removeLast() }
        lines = l
    }

    var body: some View {
        let digits = max(2, String(lines.count).count)
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(lines.indices, id: \.self) { i in
                    HStack(alignment: .firstTextBaseline, spacing: 12) {
                        Text(String(i + 1))
                            .foregroundStyle(.tertiary)
                            .frame(width: CGFloat(digits) * 7.5 + 4, alignment: .trailing)
                        Text(verbatim: lines[i].isEmpty ? " " : String(lines[i]))
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .frame(height: 17)
                }
            }
            .font(.system(size: 12, design: .monospaced))
            .textSelection(.enabled)
            .padding(.vertical, 10)
            .padding(.horizontal, 10)
        }
    }
}
