import AppKit
import SwiftUI

/// One entry of a folder listing.
struct FileEntry: Identifiable, Equatable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64
    var id: String { url.path }
}

/// Folder listings of the Files pane, read lazily and off the main thread.
@MainActor
@Observable
final class FolderTree {
    /// Listing by folder path; a missing key means "not read yet".
    var children: [String: [FileEntry]] = [:]
    /// Entries left out of a listing because the folder is very large.
    var omitted: [String: Int] = [:]
    /// Folders that could not be read.
    var unreadable: Set<String> = []

    static let limit = 400

    func load(_ folder: URL, showHidden: Bool) async {
        let limit = Self.limit
        let result = await Task.detached(priority: .userInitiated) { () -> (entries: [FileEntry], omitted: Int)? in
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isPackageKey]
            guard let urls = try? FileManager.default.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: keys, options: showHidden ? [] : [.skipsHiddenFiles]) else { return nil }
            var entries = urls.compactMap { url -> FileEntry? in
                let name = url.lastPathComponent
                if name == ".DS_Store" { return nil }
                let v = try? url.resourceValues(forKeys: Set(keys))
                // An app or other package is one item, as in Finder.
                let dir = (v?.isDirectory ?? false) && !(v?.isPackage ?? false)
                return FileEntry(url: url, name: name, isDirectory: dir, size: Int64(v?.fileSize ?? 0))
            }
            entries.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            let extra = max(0, entries.count - limit)
            return (Array(entries.prefix(limit)), extra)
        }.value
        let key = folder.path
        if let result {
            unreadable.remove(key)
            if children[key] != result.entries { children[key] = result.entries }
            omitted[key] = result.omitted
        } else {
            unreadable.insert(key)
            children[key] = []
        }
    }

    /// Read the root and every expanded folder under it again.
    func reload(root: URL, expanded: Set<String>, showHidden: Bool) async {
        await load(root, showHidden: showHidden)
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for path in expanded.sorted() where path.hasPrefix(prefix) {
            await load(URL(fileURLWithPath: path, isDirectory: true), showHidden: showHidden)
        }
    }
}

/// The session's working folder as a tree; a click on a file previews it in place.
struct FilesPane: View {
    @Bindable var session: Session
    @State private var tree = FolderTree()
    /// Changes against the last git commit; nil when the folder is not in a repository.
    @State private var git: GitSnapshot?
    @AppStorage("filesShowHidden") private var showHidden = false

    private struct Row: Identifiable {
        let entry: FileEntry
        let depth: Int
        var id: String { entry.id }
    }

    var body: some View {
        let produced = ArtifactIndex.items(for: session)
        VStack(spacing: 0) {
            if let item = selectedItem(produced) {
                ArtifactDetail(item: item, session: session, onBack: { session.artifactSelection = nil })
                    .id(item.id)
            } else {
                header
                Divider()
                listing(produced)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Read again when the folder changes, and whenever the agent finishes a step (it may have written files).
        .task(id: reloadKey) { await reload() }
    }

    private func reload() async {
        let root = session.workingDirectory
        await tree.reload(root: root, expanded: session.expandedFolders, showHidden: showHidden)
        let snapshot = await Task.detached(priority: .utility) { Git.snapshot(of: root) }.value
        if snapshot != git { git = snapshot }
    }

    private var reloadKey: String {
        let liveDone = session.live?.toolCalls.filter { $0.finishedAt != nil }.count ?? 0
        return "\(session.workingDirectory.path)|\(showHidden)|\(session.messages.count)|\(liveDone)"
    }

    /// The file or widget being previewed, if any.
    private func selectedItem(_ produced: [ArtifactRef]) -> ArtifactRef? {
        guard let id = session.artifactSelection else { return nil }
        if let known = produced.first(where: { $0.id == id }) {
            guard known.kind == .file, let url = known.url else { return known }
            var item = known
            item.version += "|" + Self.modified(url)
            return item
        }
        guard id.hasPrefix("/") else { return nil }
        let url = URL(fileURLWithPath: id)
        return ArtifactRef(id: id, kind: .file, title: url.lastPathComponent, url: url, version: Self.modified(url), created: false)
    }

    /// Modification time as a string, so a preview reloads when the file changes on disk.
    private static func modified(_ url: URL) -> String {
        let date = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? nil
        return String(date?.timeIntervalSince1970 ?? 0)
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "folder.fill").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.workingDirectory.lastPathComponent).font(.callout.weight(.semibold)).lineLimit(1)
                Text(session.workingDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    .help(session.workingDirectory.path)
            }
            Spacer(minLength: 6)
            if let git {
                HStack(spacing: 4) {
                    if let branch = git.branch {
                        Label(branch, systemImage: "arrow.triangle.branch").labelStyle(.titleAndIcon).lineLimit(1)
                    }
                    if let total = git.folders[git.root] { ChangeCounts(change: total) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(git.isEmpty ? "No changes since the last commit" : "\(git.files.count) changed files since the last commit")
            }
            HStack(spacing: 2) {
                iconButton(showHidden ? "eye" : "eye.slash", help: showHidden ? "Hide hidden files" : "Show hidden files") { showHidden.toggle() }
                iconButton("arrow.clockwise", help: "Read the folder again") { Task { await reload() } }
                iconButton("arrow.up.forward.app", help: "Open in Finder") { NSWorkspace.shared.open(session.workingDirectory) }
                iconButton("folder.badge.gearshape", help: "Choose another working folder") { session.chooseWorkingFolder() }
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

    // MARK: Listing

    private func listing(_ produced: [ArtifactRef]) -> some View {
        let root = session.workingDirectory
        let rows = flatten(root, depth: 0)
        // What the agent made that the tree cannot show: widgets, and files written outside the folder.
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let extras = produced.filter { $0.kind == .widget || !$0.id.hasPrefix(prefix) }
        let touched = Dictionary(uniqueKeysWithValues: produced.filter { $0.kind == .file }.map { ($0.id, $0.created) })
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if !extras.isEmpty {
                    sectionTitle("From this session")
                    ForEach(extras.reversed()) { item in
                        extraRow(item)
                    }
                    sectionTitle(root.lastPathComponent)
                }
                if tree.unreadable.contains(root.path) {
                    note("This folder cannot be read.")
                } else if tree.children[root.path] == nil {
                    ProgressView().controlSize(.small).padding(14)
                } else if rows.isEmpty {
                    note("This folder is empty. Files the agent creates here appear in this list.")
                }
                ForEach(rows) { row in
                    entryRow(row, touched: touched[row.entry.url.standardizedFileURL.path])
                }
                if let n = tree.omitted[root.path], n > 0 { note("… and \(n) more items") }
            }
            .padding(.vertical, 6)
        }
    }

    /// The git change of a row: a file's own, or the sum of what changed inside a folder.
    private func gitChange(_ e: FileEntry) -> GitChange? {
        guard let git else { return nil }
        // Git's paths are standardised ("/tmp/x"), a listing's may not be ("/private/tmp/x").
        let key = e.url.standardizedFileURL.path
        return git.files[key] ?? (e.isDirectory ? git.folders[key] : nil)
    }

    private func flatten(_ folder: URL, depth: Int) -> [Row] {
        guard let entries = tree.children[folder.path] else { return [] }
        var out: [Row] = []
        for e in entries {
            out.append(Row(entry: e, depth: depth))
            if e.isDirectory, session.expandedFolders.contains(e.url.path), depth < 12 {
                out += flatten(e.url, depth: depth + 1)
            }
        }
        return out
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .padding(.bottom, 3)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.callout).foregroundStyle(.tertiary)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func extraRow(_ item: ArtifactRef) -> some View {
        Button { session.artifactSelection = item.id } label: {
            HStack(spacing: 6) {
                Image(systemName: ArtifactDetail.symbol(item)).frame(width: 16).foregroundStyle(.secondary)
                Text(item.title).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Text(item.kind == .widget ? "widget" : "outside the folder").font(.caption).foregroundStyle(.tertiary)
            }
            .font(.callout)
            .padding(.leading, 26)
            .padding(.trailing, 12)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(item.url?.path ?? item.title)
    }

    private func entryRow(_ row: Row, touched: Bool?) -> some View {
        let e = row.entry
        let open = session.expandedFolders.contains(e.url.path)
        return Button {
            if e.isDirectory {
                session.expandedFolders.formSymmetricDifference([e.url.path])
                if !open { Task { await tree.load(e.url, showHidden: showHidden) } }
            } else {
                session.artifactSelection = e.url.standardizedFileURL.path
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0))
                    .opacity(e.isDirectory ? 1 : 0)
                    .frame(width: 10)
                Image(systemName: e.isDirectory ? "folder" : ArtifactDetail.symbol(ext: e.url.pathExtension.lowercased()))
                    .frame(width: 16)
                    .foregroundStyle(e.isDirectory ? Color.accentColor : Color.secondary)
                Text(e.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(e.name.hasPrefix(".") ? .secondary : .primary)
                Spacer(minLength: 6)
                if let change = gitChange(e) {
                    ChangeCounts(change: change)
                } else if let touched {
                    Text(touched ? "new" : "edited")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                        .foregroundStyle(Color.accentColor)
                        .help("Changed by the agent in this session")
                } else if !e.isDirectory {
                    Text(ByteCountFormatter.string(fromByteCount: e.size, countStyle: .file))
                        .font(.caption).monospacedDigit().foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
            .padding(.leading, 10 + CGFloat(row.depth) * 16)
            .padding(.trailing, 12)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(e.url.path)
        .contextMenu {
            Button("Attach to the next message") { session.attach([e.url]) }
            Divider()
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([e.url]) }
            Button("Open with the default app") { NSWorkspace.shared.open(e.url) }
            Button("Copy path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(e.url.path, forType: .string)
            }
        }
    }
}

/// "+12 −3" in green and red, as git counts a change; "new" for something not tracked yet without counts.
struct ChangeCounts: View {
    let change: GitChange

    var body: some View {
        HStack(spacing: 4) {
            if let a = change.added, a > 0 {
                Text("+\(a)").foregroundStyle(Color(nsColor: .systemGreen))
            }
            if let r = change.removed, r > 0 {
                Text("−\(r)").foregroundStyle(Color(nsColor: .systemRed))
            }
            if (change.added ?? 0) == 0 && (change.removed ?? 0) == 0 {
                Text(change.code == "?" || change.code == "A" ? "new" : change.code == "D" ? "deleted" : "changed")
                    .foregroundStyle(Color(nsColor: change.code == "D" ? .systemRed : .systemGreen))
            }
        }
        .font(.caption.weight(.medium))
        .monospacedDigit()
        .help("Compared with the last git commit")
    }
}

// MARK: - Folder and attachment helpers

extension Session {
    func chooseWorkingFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = workingDirectory
        panel.prompt = "Use Folder"
        panel.message = "The agent reads and writes files relative to this folder."
        if panel.runModal() == .OK, let url = panel.url {
            workingDirectory = url
            artifactSelection = nil
            touch()
        }
    }

    /// Add files or folders to the next message. Images go to a vision model as pictures; everything
    /// else is handed over as a path the agent can read.
    func attach(_ urls: [URL]) {
        let vision = ModelStore.shared.detailsByName[model]?.supportsVision ?? false
        for url in urls {
            let ext = url.pathExtension.lowercased()
            if vision, ["png", "jpg", "jpeg", "gif", "heic", "tiff", "bmp", "webp"].contains(ext),
               draftImages.count < 4, let b64 = ImageUtil.base64JPEG(url) {
                draftImages.append(b64)
            } else if !draftAttachments.contains(where: { $0.standardizedFileURL == url.standardizedFileURL }),
                      draftAttachments.count < 20 {
                draftAttachments.append(url)
            }
        }
    }
}
