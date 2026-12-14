import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Tabs of the right-hand workspace pane.
enum WorkspaceTab: String, Hashable, CaseIterable {
    case files, browser, tasks, environment

    var title: String {
        switch self {
        case .files: return "Files"
        case .browser: return "Browser"
        case .tasks: return "Tasks"
        case .environment: return "Environment"
        }
    }

    var symbol: String {
        switch self {
        case .files: return "folder"
        case .browser: return "safari"
        case .tasks: return "list.bullet.rectangle"
        case .environment: return "gauge.with.dots.needle.50percent"
        }
    }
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
    /// Show a file or widget in the Files pane.
    func openArtifact(_ id: String) {
        artifactSelection = id
        showArtifacts = true
        workspaceTab = .files
    }

    func isShown(_ tab: WorkspaceTab) -> Bool {
        switch tab {
        case .files: return showArtifacts
        case .browser: return showBrowser
        case .tasks: return showInspector
        case .environment: return showEnvironment
        }
    }

    func setShown(_ tab: WorkspaceTab, _ on: Bool) {
        switch tab {
        case .files: showArtifacts = on
        case .browser: showBrowser = on
        case .tasks: showInspector = on
        case .environment: showEnvironment = on
        }
        if on { workspaceTab = tab }
    }

    /// Open panes, in tab order.
    var openTabs: [WorkspaceTab] { WorkspaceTab.allCases.filter(isShown) }
}

// MARK: - Workspace pane

/// The right-hand pane: files, browser, tasks and environment as tabs of one resizable column.
struct WorkspacePane: View {
    @Bindable var session: Session
    let tabs: [WorkspaceTab]

    private var active: WorkspaceTab {
        tabs.contains(session.workspaceTab) ? session.workspaceTab : (tabs.first ?? .files)
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            Divider()
            switch active {
            case .files: FilesPane(session: session)
            case .browser: BrowserPane(controller: session.browser)
            case .tasks: TasksPane(session: session)
            case .environment: EnvironmentPane(session: session)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(tabs, id: \.self) { tab in
                HStack(spacing: 5) {
                    Image(systemName: tab.symbol).font(.caption)
                    Text(tab.title).font(.callout).lineLimit(1)
                    Button { session.setShown(tab, false) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                            .frame(width: 14, height: 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .help("Close \(tab.title)")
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
}

// MARK: - Preview

/// Header + preview of one artifact.
struct ArtifactDetail: View {
    let item: ArtifactRef
    let session: Session
    /// Shown as a back chevron in the header when set.
    var onBack: (() -> Void)? = nil

    enum Mode: String { case rendered, source }
    @State private var mode: Mode = .rendered
    @State private var content: LoadedFile?
    @State private var copied = false

    static let maxBytes = 400 * 1024

    static func symbol(_ item: ArtifactRef) -> String {
        if item.kind == .widget { return "rectangle.3.group" }
        return symbol(ext: Self.ext(item))
    }

    static func symbol(ext: String) -> String {
        switch ext {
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
            if let onBack {
                Button(action: onBack) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Back to the folder")
            }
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
                SourceTextView(document: content.document ?? SourceDocument(text: content.text, ext: ""), marks: content.marks)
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
            let html = w.html
            let document = await Task.detached(priority: .userInitiated) { SourceDocument(text: html, ext: "html") }.value
            content = LoadedFile(text: html, document: document)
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
    /// The text cut into lines and coloured, for the source view.
    var document: SourceDocument?
    /// Lines that differ from the last git commit.
    var marks: [Int: LineMark] = [:]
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
        let document = SourceDocument(text: text, ext: url.pathExtension.lowercased())
        return LoadedFile(text: text, document: document, marks: Git.lineMarks(for: url, lineCount: document.lines.count), note: note)
    }
}
