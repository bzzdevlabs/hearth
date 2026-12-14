import Foundation

/// How a file differs from the last commit.
struct GitChange: Equatable, Sendable {
    /// "M" modified, "A" added, "D" deleted, "?" not tracked yet.
    var code: Character
    var added: Int?
    var removed: Int?
}

/// Change marker of one line in the source view.
enum LineMark: Equatable, Sendable {
    case added, modified
    /// Lines were removed just below this one.
    case removedBelow
}

/// Changes of a working folder against its last commit.
struct GitSnapshot: Equatable, Sendable {
    var root = ""
    var branch: String?
    /// By absolute path (folders that are entirely untracked have an entry too).
    var files: [String: GitChange] = [:]
    /// Summed line counts of the changed files under each folder, by absolute folder path.
    var folders: [String: GitChange] = [:]

    var isEmpty: Bool { files.isEmpty }
}

/// Read-only git queries for the Files pane. Nothing here writes to a repository.
enum Git {
    /// A real git binary. `/usr/bin/git` is not used: on a Mac without developer tools it only opens
    /// an install dialog.
    static let binary: String? = [
        "/Library/Developer/CommandLineTools/usr/bin/git", "/Applications/Xcode.app/Contents/Developer/usr/bin/git",
        "/opt/homebrew/bin/git", "/usr/local/bin/git",
    ].first { FileManager.default.isExecutableFile(atPath: $0) }

    /// The repository that holds `folder`, if any (found without running git).
    static func repositoryRoot(of folder: URL) -> URL? {
        var dir = folder.standardizedFileURL
        for _ in 0..<12 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) { return dir }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { return nil }
            dir = parent
        }
        return nil
    }

    private static func run(_ arguments: [String], in directory: URL) -> Data? {
        guard let binary else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: binary)
        p.arguments = ["-C", directory.path, "-c", "core.quotepath=off"] + arguments
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"   // never take the index lock away from the user's own git
        env["GIT_TERMINAL_PROMPT"] = "0"
        p.environment = env
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    /// Changed files of the repository that holds `folder`; nil when it is not in a repository.
    static func snapshot(of folder: URL) -> GitSnapshot? {
        guard let root = repositoryRoot(of: folder),
              let status = run(["status", "--porcelain=v1", "-z", "--no-renames"], in: root) else { return nil }
        var snap = GitSnapshot(root: root.path)
        if let head = try? String(contentsOf: root.appendingPathComponent(".git/HEAD"), encoding: .utf8) {
            let line = head.trimmingCharacters(in: .whitespacesAndNewlines)
            snap.branch = line.hasPrefix("ref: refs/heads/") ? String(line.dropFirst(16)) : String(line.prefix(8))
        }
        func absolute(_ relative: String) -> String {
            root.path + "/" + (relative.hasSuffix("/") ? String(relative.dropLast()) : relative)
        }
        for entry in status.split(separator: 0) {
            let line = String(decoding: entry, as: UTF8.self)
            guard line.count > 3 else { continue }
            let xy = line.prefix(2)
            let path = absolute(String(line.dropFirst(3)))
            let code: Character = xy == "??" ? "?" : xy.contains("D") ? "D" : xy.contains("A") ? "A" : "M"
            snap.files[path] = GitChange(code: code)
        }
        // Line counts against the last commit (nothing when there is no commit yet).
        if let numstat = run(["diff", "--numstat", "-z", "--no-renames", "HEAD"], in: root) {
            for entry in numstat.split(separator: 0) {
                let fields = String(decoding: entry, as: UTF8.self).split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count == 3 else { continue }
                let path = absolute(String(fields[2]))
                var change = snap.files[path] ?? GitChange(code: "M")
                change.added = Int(fields[0])
                change.removed = Int(fields[1])
                snap.files[path] = change
            }
        }
        // Files not tracked yet count as all new.
        for (path, change) in snap.files where change.code == "?" || (change.code == "A" && change.added == nil) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue,
                  let size = try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int, size <= 512 * 1024,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)), !data.prefix(4000).contains(0) else { continue }
            var lines = data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
            if let last = data.last, last != 10 { lines += 1 }
            snap.files[path]?.added = lines
            snap.files[path]?.removed = 0
        }
        for (path, change) in snap.files {
            var dir = (path as NSString).deletingLastPathComponent
            while dir.count >= snap.root.count {
                var sum = snap.folders[dir] ?? GitChange(code: "M", added: 0, removed: 0)
                sum.added = (sum.added ?? 0) + (change.added ?? 0)
                sum.removed = (sum.removed ?? 0) + (change.removed ?? 0)
                snap.folders[dir] = sum
                if dir == snap.root { break }
                dir = (dir as NSString).deletingLastPathComponent
            }
        }
        return snap
    }

    /// Which lines of `file` differ from the last commit (1-based line numbers).
    static func lineMarks(for file: URL, lineCount: Int) -> [Int: LineMark] {
        let folder = file.deletingLastPathComponent()
        guard let root = repositoryRoot(of: folder) else { return [:] }
        // Not tracked: the whole file is new. (Ignored files are left unmarked.)
        if run(["ls-files", "--error-unmatch", "--", file.path], in: root) == nil {
            guard let ignored = run(["status", "--porcelain=v1", "-z", "--", file.path], in: root), !ignored.isEmpty else { return [:] }
            return Dictionary(uniqueKeysWithValues: (1...max(lineCount, 1)).map { ($0, LineMark.added) })
        }
        guard let diff = run(["diff", "-U0", "--no-color", "--no-ext-diff", "HEAD", "--", file.path], in: root) else { return [:] }
        var marks: [Int: LineMark] = [:]
        for line in String(decoding: diff, as: UTF8.self).split(separator: "\n") where line.hasPrefix("@@") {
            // @@ -a,b +c,d @@   (b and d default to 1)
            let parts = line.split(separator: " ")
            guard parts.count >= 3 else { continue }
            func range(_ s: Substring) -> (Int, Int) {
                let nums = s.dropFirst().split(separator: ",")
                return (Int(nums.first ?? "0") ?? 0, nums.count > 1 ? (Int(nums[1]) ?? 1) : 1)
            }
            let (_, oldCount) = range(parts[1])
            let (start, newCount) = range(parts[2])
            if newCount == 0 {
                if marks[max(start, 1)] == nil { marks[max(start, 1)] = .removedBelow }
            } else {
                for n in start..<(start + newCount) { marks[n] = oldCount == 0 ? .added : .modified }
            }
        }
        return marks
    }
}
