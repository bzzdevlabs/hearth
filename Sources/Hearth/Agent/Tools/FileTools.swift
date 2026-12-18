import Foundation

/// Built-in file tools: read_file, write_file, edit_file, list_dir, search_files.
enum FileTools {
    static let all: [AgentTool] = [
        ReadFileTool(), WriteFileTool(), EditFileTool(), ListDirTool(), SearchFilesTool(),
    ]
}

// MARK: - Shared helpers

private let skippedDirNames: Set<String> = [".git", "node_modules", ".build", "DerivedData", "__pycache__", ".venv"]

/// Path relative to the working directory when inside it, else absolute.
private func displayPath(_ url: URL, _ ctx: ToolContext) -> String {
    let root = ctx.workingDirectory.standardizedFileURL.path
    let p = url.standardizedFileURL.path
    if p == root { return "." }
    if p.hasPrefix(root.hasSuffix("/") ? root : root + "/") { return String(p.dropFirst(root.hasSuffix("/") ? root.count : root.count + 1)) }
    return p
}

private func pathArg(_ args: JSONValue) -> String? {
    for k in ["path", "file_path", "filepath", "file", "filename"] {
        if let s = args.string(k)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
    }
    return nil
}

private func requirePath(_ args: JSONValue) throws -> String {
    if let p = pathArg(args) { return p }
    throw ToolError("Missing required argument `path` (file path, relative to the working directory or absolute).")
}

/// String argument that tolerates objects/arrays (serialised as JSON) and distinguishes missing from empty.
private func textArg(_ args: JSONValue, _ key: String) -> String? {
    guard let v = args[key] else { return nil }
    switch v {
    case .null: return nil
    case .object, .array: return v.jsonString(pretty: true)
    default: return v.stringValue
    }
}

private func humanSize(_ bytes: Int) -> String {
    if bytes < 1024 { return "\(bytes) B" }
    let units = ["KB", "MB", "GB", "TB"]
    var v = Double(bytes) / 1024
    var i = 0
    while v >= 1024, i < units.count - 1 { v /= 1024; i += 1 }
    return String(format: v < 10 ? "%.1f %@" : "%.0f %@", v, units[i])
}

private func lineCount(_ s: String) -> Int {
    if s.isEmpty { return 0 }
    var n = 1
    for u in s.utf8 where u == 10 { n += 1 }
    if s.hasSuffix("\n") { n -= 1 }
    return n
}

private func levenshtein(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b)
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var prev = Array(0...b.count)
    for i in 1...a.count {
        var cur = [i] + Array(repeating: 0, count: b.count)
        for j in 1...b.count {
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        }
        prev = cur
    }
    return prev[b.count]
}

private func missingFileMessage(_ raw: String, _ url: URL, _ ctx: ToolContext) -> String {
    let fm = FileManager.default
    let parent = url.deletingLastPathComponent()
    var isDir: ObjCBool = false
    guard fm.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
        return "File not found: \(raw). Its directory \(displayPath(parent, ctx)) does not exist either. Use list_dir (or search_files with a glob) to find the right path."
    }
    let target = url.lastPathComponent.lowercased()
    let names = (try? fm.contentsOfDirectory(atPath: parent.path)) ?? []
    let scored: [(String, Int)] = names.compactMap { n in
        let l = n.lowercased()
        var score = levenshtein(l, target)
        if l.contains(target) || target.contains(l) { score = min(score, 1) }
        if l.hasPrefix(String(target.prefix(3))) { score = min(score, 3) }
        let maxDist = max(3, target.count / 3)
        return score <= maxDist ? (n, score) : nil
    }.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0 < $1.0 }
    var msg = "File not found: \(raw)."
    if scored.isEmpty {
        msg += " Directory \(displayPath(parent, ctx)) has \(names.count) entries but none with a similar name. Use list_dir or search_files to locate it."
    } else {
        msg += " Similar names in \(displayPath(parent, ctx)): " + scored.prefix(5).map { $0.0 }.joined(separator: ", ") + "."
    }
    return msg
}

// MARK: - read_file

private struct ReadFileTool: AgentTool {
    let name = "read_file"
    let summary = "Read a text file and return it with line numbers. Use offset/limit to page through large files."
    let risk = ToolRisk.read
    let group = ToolGroup.files
    var parameters: JSONValue {
        .schema([
            ("path", "string", "File path, relative to the working directory or absolute."),
            ("offset", "integer", "First line to read, 1-based. Default 1."),
            ("limit", "integer", "Maximum number of lines. Default 400."),
        ], required: ["path"])
    }

    func preview(_ args: JSONValue) -> String { "Read \(pathArg(args) ?? "?")" }

    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let raw = try requirePath(args)
        let url = ctx.resolve(raw)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ToolError(missingFileMessage(raw, url, ctx))
        }
        if isDir.boolValue { throw ToolError("`\(raw)` is a directory, not a file. Use list_dir to see what is inside.") }

        let maxBytes = 8_000_000
        let fileSize = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
        let data: Data
        do {
            let fh = try FileHandle(forReadingFrom: url)
            defer { try? fh.close() }
            data = try fh.read(upToCount: maxBytes) ?? Data()
        } catch {
            throw ToolError("Cannot read \(raw): \(error.localizedDescription)")
        }
        if data.prefix(8192).contains(0) {
            return ToolOutput("\(raw) is a binary file (\(humanSize(fileSize)), .\(url.pathExtension.isEmpty ? "no extension" : url.pathExtension)). Not shown. Use run_command (e.g. `file`, `xxd | head`) if you need to inspect it.")
        }

        let offset = max(1, args.int("offset") ?? 1)
        let limit = min(max(1, args.int("limit") ?? 400), 5000)

        let text = String(decoding: data, as: UTF8.self)
        if text.isEmpty { return ToolOutput("\(displayPath(url, ctx)) is empty (0 bytes).") }
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        let total = lines.count
        let partialFile = fileSize > maxBytes
        guard offset <= total else {
            throw ToolError("offset \(offset) is past the end of \(raw), which has \(total) lines. Use an offset between 1 and \(total).")
        }

        let budget = 24_000
        var out = ""
        var n = offset
        let last = min(total, offset - 1 + limit)
        while n <= last {
            var line = lines[n - 1]
            if line.hasSuffix("\r") { line.removeLast() }
            if line.count > 2000 { line = String(line.prefix(2000)) + " … [line truncated]" }
            let numWidth = max(4, String(total).count)
            let row = "\(String(repeating: " ", count: numWidth - String(n).count))\(n)\t\(line)\n"
            if out.count + row.count > budget && n > offset { break }
            out += row
            n += 1
        }
        let shownLast = n - 1
        var header = "\(displayPath(url, ctx)) — lines \(offset)-\(shownLast) of \(total)\(partialFile ? "+" : "")"
        header += "\n"
        var footer = ""
        if shownLast < total {
            footer = "\n[\(total - shownLast) more lines\(partialFile ? " (file is \(humanSize(fileSize)); only the first 8 MB is readable)" : ""). Continue with offset=\(shownLast + 1).]"
        }
        return ToolOutput((header + out + footer).clipped(26_000))
    }
}

// MARK: - write_file

/// Resolve symlinks (e.g. /tmp -> /private/tmp) through the deepest existing ancestor, so comparisons are reliable
/// even for paths that do not exist yet.
private func canonicalPath(_ url: URL) -> String {
    var existing = url.standardizedFileURL
    var rest: [String] = []
    while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
        rest.insert(existing.lastPathComponent, at: 0)
        existing = existing.deletingLastPathComponent()
    }
    var p = existing.resolvingSymlinksInPath().path
    for r in rest { p += (p.hasSuffix("/") ? "" : "/") + r }
    return p
}

private func riskForPath(_ args: JSONValue, _ ctx: ToolContext) -> ToolRisk {
    guard let raw = pathArg(args) else { return .write }
    let url = ctx.resolve(raw)
    if ctx.isInsideWorkingDirectory(url) { return .write }
    let root = canonicalPath(ctx.workingDirectory)
    let p = canonicalPath(url)
    return (p == root || p.hasPrefix(root.hasSuffix("/") ? root : root + "/")) ? .write : .execute
}

private struct WriteFileTool: AgentTool {
    let name = "write_file"
    let summary = "Create a file or fully overwrite it with the given content. Creates parent folders. For small changes to an existing file use edit_file instead."
    let risk = ToolRisk.write
    let group = ToolGroup.files
    var parameters: JSONValue {
        .schema([
            ("path", "string", "File path, relative to the working directory or absolute."),
            ("content", "string", "Complete new content of the file."),
        ], required: ["path", "content"])
    }

    func effectiveRisk(_ args: JSONValue, _ ctx: ToolContext) -> ToolRisk { riskForPath(args, ctx) }

    func preview(_ args: JSONValue) -> String {
        let n = lineCount(textArg(args, "content") ?? "")
        return "Write \(pathArg(args) ?? "?") (\(n) line\(n == 1 ? "" : "s"))"
    }

    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let raw = try requirePath(args)
        guard let content = textArg(args, "content") else {
            throw ToolError("Missing required argument `content` (the full text to write; use \"\" for an empty file).")
        }
        let url = ctx.resolve(raw)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let existed = fm.fileExists(atPath: url.path, isDirectory: &isDir)
        if existed && isDir.boolValue { throw ToolError("`\(raw)` is a directory. Give a file path such as \(raw)/name.txt.") }
        do {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(content.utf8).write(to: url, options: .atomic)
        } catch {
            throw ToolError("Could not write \(raw): \(error.localizedDescription)")
        }
        let bytes = content.utf8.count
        let n = lineCount(content)
        return ToolOutput("\(existed ? "Overwrote" : "Created") \(displayPath(url, ctx)): \(bytes) bytes, \(n) line\(n == 1 ? "" : "s").")
    }
}

// MARK: - edit_file

private struct EditFileTool: AgentTool {
    let name = "edit_file"
    let summary = "Change part of an existing file: replace old_text (a few lines copied from the file, enough to be unique) with new_text. The way to fix or modify code: send only the lines that change, never the whole file."
    let risk = ToolRisk.write
    let group = ToolGroup.files
    var parameters: JSONValue {
        .schema([
            ("path", "string", "File to edit."),
            ("old_text", "string", "Exact text to find, copied from the file. Include enough surrounding lines to be unique."),
            ("new_text", "string", "Replacement text (empty string deletes old_text)."),
            ("replace_all", "boolean", "Replace every occurrence instead of requiring a unique match. Default false."),
        ], required: ["path", "old_text", "new_text"])
    }

    func effectiveRisk(_ args: JSONValue, _ ctx: ToolContext) -> ToolRisk { riskForPath(args, ctx) }

    func preview(_ args: JSONValue) -> String {
        let old = lineCount(textArg(args, "old_text") ?? "")
        let new = lineCount(textArg(args, "new_text") ?? "")
        return "Edit \(pathArg(args) ?? "?") (\(old) → \(new) lines)"
    }

    /// The one run of lines in `content` equal to the lines of `old` once leading and trailing whitespace is
    /// ignored (blank lines at the ends of `old` dropped); nil when there is none or more than one.
    static func looseMatch(_ old: String, in content: String) -> Range<Int>? {
        func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }
        var want = old.components(separatedBy: "\n").map(norm)
        while let f = want.first, f.isEmpty { want.removeFirst() }
        while let l = want.last, l.isEmpty { want.removeLast() }
        guard !want.isEmpty, want.contains(where: { $0.count > 3 }) else { return nil }
        let have = content.components(separatedBy: "\n").map(norm)
        guard have.count >= want.count else { return nil }
        var found: Range<Int>?
        for i in 0...(have.count - want.count) where have[i] == want[0] {
            if Array(have[i..<(i + want.count)]) == want {
                if found != nil { return nil }
                found = i..<(i + want.count)
            }
        }
        return found
    }

    private func occurrences(of needle: String, in hay: String) -> [Range<String.Index>] {
        var result: [Range<String.Index>] = []
        var from = hay.startIndex
        while from < hay.endIndex, let r = hay.range(of: needle, options: .literal, range: from..<hay.endIndex) {
            result.append(r)
            from = r.upperBound
            if result.count > 10_000 { break }
        }
        return result
    }

    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let raw = try requirePath(args)
        guard var old = textArg(args, "old_text"), !old.isEmpty else {
            throw ToolError("Missing or empty `old_text`. Pass the exact existing text to replace (use read_file first). To create or fully replace a file use write_file.")
        }
        guard var new = textArg(args, "new_text") else {
            throw ToolError("Missing `new_text`. Pass the replacement text, or \"\" to delete old_text.")
        }
        if old == new { throw ToolError("old_text and new_text are identical, so nothing would change.") }
        let replaceAll = args.bool("replace_all") ?? false

        let url = ctx.resolve(raw)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ToolError(missingFileMessage(raw, url, ctx) + " (edit_file only edits existing files; use write_file to create one.)")
        }
        if isDir.boolValue { throw ToolError("`\(raw)` is a directory, not a file.") }
        var content: String
        do { content = try String(contentsOf: url, encoding: .utf8) } catch {
            throw ToolError("Cannot edit \(raw): it is not a readable UTF-8 text file.")
        }

        var matches = occurrences(of: old, in: content)
        if matches.isEmpty, content.contains("\r\n"), !old.contains("\r") {
            // File uses CRLF line endings; retry with the model's text converted.
            let crlfOld = old.replacingOccurrences(of: "\n", with: "\r\n")
            let m2 = occurrences(of: crlfOld, in: content)
            if !m2.isEmpty { matches = m2; old = crlfOld; new = new.replacingOccurrences(of: "\n", with: "\r\n") }
        }

        if matches.isEmpty, !replaceAll, let loose = Self.looseMatch(old, in: content) {
            // Same lines, different indentation or trailing spaces: small models rarely copy whitespace exactly,
            // and an edit that fails pushes them to rewrite the whole file. Apply it, keeping the file's indentation.
            let lines = content.components(separatedBy: "\n")
            let fileIndent = String(lines[loose.lowerBound].prefix { $0 == " " || $0 == "\t" })
            let oldFirst = old.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
            let oldIndent = String(oldFirst.prefix { $0 == " " || $0 == "\t" })
            let replacement = new.components(separatedBy: "\n").map { line -> String in
                if line.trimmingCharacters(in: .whitespaces).isEmpty { return line }
                return oldIndent != fileIndent && line.hasPrefix(oldIndent) ? fileIndent + line.dropFirst(oldIndent.count) : line
            }
            var out = Array(lines[..<loose.lowerBound]) + replacement + Array(lines[loose.upperBound...])
            if new.isEmpty { out = Array(lines[..<loose.lowerBound]) + Array(lines[loose.upperBound...]) }
            do { try Data(out.joined(separator: "\n").utf8).write(to: url, options: .atomic) } catch {
                throw ToolError("Could not write \(raw): \(error.localizedDescription)")
            }
            return ToolOutput("Edited \(displayPath(url, ctx)): replaced lines \(loose.lowerBound + 1)-\(loose.upperBound) (matched ignoring indentation and trailing spaces).")
        }
        if matches.isEmpty {
            var msg = "old_text was not found in \(raw). It must match the file exactly, including whitespace, indentation and line breaks."
            let firstLine = old.components(separatedBy: "\n").first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?
                .trimmingCharacters(in: .whitespaces) ?? ""
            if !firstLine.isEmpty {
                let fileLines = content.components(separatedBy: "\n")
                let hits = fileLines.enumerated().filter { $0.element.trimmingCharacters(in: .whitespaces) == firstLine }.map { $0.offset + 1 }
                if let h = hits.first {
                    msg += " The first line of old_text does appear at line \(h), so a later line or the indentation differs."
                } else if let h = fileLines.enumerated().first(where: { $0.element.contains(firstLine) }) {
                    msg += " Part of the first line appears at line \(h.offset + 1), but not as a whole."
                }
            }
            msg += " Call read_file on this file and copy the text exactly, or use a shorter old_text."
            throw ToolError(msg)
        }
        if matches.count > 1 && !replaceAll {
            let lines = matches.prefix(8).map { m in String(content[..<m.lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }) }
            throw ToolError("old_text occurs \(matches.count) times in \(raw) (near lines \(lines.joined(separator: ", "))). Add more surrounding lines to old_text so it matches exactly once, or set replace_all to true to replace all \(matches.count).")
        }

        let firstLineNo = content[..<matches[0].lowerBound].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        if replaceAll {
            for r in matches.reversed() { content.replaceSubrange(r, with: new) }
        } else {
            content.replaceSubrange(matches[0], with: new)
        }
        do { try Data(content.utf8).write(to: url, options: .atomic) } catch {
            throw ToolError("Could not write \(raw): \(error.localizedDescription)")
        }
        return ToolOutput("Edited \(displayPath(url, ctx)): replaced \(replaceAll ? matches.count : 1) occurrence\(replaceAll && matches.count != 1 ? "s" : "") (first at line \(firstLineNo)). File now has \(lineCount(content)) lines.")
    }
}

// MARK: - list_dir

private struct ListDirTool: AgentTool {
    let name = "list_dir"
    let summary = "List files and folders as an indented tree (folders first, file sizes shown). Skips .git, node_modules, .build and similar."
    let risk = ToolRisk.read
    let group = ToolGroup.files
    var parameters: JSONValue {
        .schema([
            ("path", "string", "Directory to list. Default: the working directory."),
            ("depth", "integer", "How many levels to show, 1-4. Default 2."),
        ], required: [])
    }

    func preview(_ args: JSONValue) -> String { "List \(pathArg(args) ?? ".")" }

    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let raw = pathArg(args) ?? "."
        let url = ctx.resolve(raw)
        let depth = min(max(1, args.int("depth") ?? 2), 4)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ToolError("Directory not found: \(raw). Check the spelling, or list its parent folder first.")
        }
        if !isDir.boolValue {
            let size = ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
            return ToolOutput("\(raw) is a file (\(humanSize(size))), not a directory. Use read_file to view it.")
        }

        let cap = 300
        var count = 0
        var truncated = false
        var lines: [String] = []

        func visibleEntries(_ dir: URL) -> [(url: URL, isDir: Bool, size: Int, isLink: Bool)] {
            let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .isSymbolicLinkKey]
            let urls = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [])) ?? []
            let items = urls.map { u -> (url: URL, isDir: Bool, size: Int, isLink: Bool) in
                let v = try? u.resourceValues(forKeys: Set(keys))
                return (u, v?.isDirectory ?? false, v?.fileSize ?? 0, v?.isSymbolicLink ?? false)
            }
            return items.sorted {
                if $0.isDir != $1.isDir { return $0.isDir }
                return $0.url.lastPathComponent.localizedCaseInsensitiveCompare($1.url.lastPathComponent) == .orderedAscending
            }
        }

        func walk(_ dir: URL, level: Int) {
            for e in visibleEntries(dir) {
                if count >= cap { truncated = true; return }
                let indent = String(repeating: "  ", count: level - 1)
                let name = e.url.lastPathComponent
                count += 1
                if e.isDir {
                    if skippedDirNames.contains(name) {
                        lines.append("\(indent)\(name)/ (skipped)")
                    } else if e.isLink {
                        lines.append("\(indent)\(name)/ (symlink)")
                    } else if level < depth {
                        lines.append("\(indent)\(name)/")
                        walk(e.url, level: level + 1)
                        if truncated { return }
                    } else {
                        let n = (try? fm.contentsOfDirectory(atPath: e.url.path))?.count ?? 0
                        lines.append("\(indent)\(name)/ (\(n) item\(n == 1 ? "" : "s"))")
                    }
                } else {
                    lines.append("\(indent)\(name) (\(humanSize(e.size)))")
                }
            }
        }
        walk(url, level: 1)

        var out = "\(displayPath(url, ctx))/ (depth \(depth))\n"
        out += lines.isEmpty ? "(empty)" : lines.joined(separator: "\n")
        if truncated { out += "\n… [stopped at \(cap) entries. List a subdirectory or lower depth to see the rest.]" }
        return ToolOutput(out)
    }
}

// MARK: - search_files

private func globToRegex(_ glob: String) -> NSRegularExpression? {
    let c = Array(glob)
    var out = "^"
    var i = 0
    var braces = 0
    while i < c.count {
        let ch = c[i]
        switch ch {
        case "*":
            if i + 1 < c.count, c[i + 1] == "*" {
                if i + 2 < c.count, c[i + 2] == "/" { out += "(.*/)?"; i += 3; continue }
                out += ".*"; i += 2; continue
            }
            out += "[^/]*"
        case "?": out += "[^/]"
        case "{": braces += 1; out += "("
        case "}": if braces > 0 { braces -= 1; out += ")" } else { out += "\\}" }
        case ",": out += braces > 0 ? "|" : ","
        case "[", "]": out += String(ch)
        default: out += NSRegularExpression.escapedPattern(for: String(ch))
        }
        i += 1
    }
    out += "$"
    return try? NSRegularExpression(pattern: out, options: [.caseInsensitive])
}

private struct SearchFilesTool: AgentTool {
    let name = "search_files"
    let summary = "Find text inside files (query = regular expression, case-insensitive) and/or find files by name (glob like *.swift). Returns path:line: text matches."
    let risk = ToolRisk.read
    let group = ToolGroup.files
    var parameters: JSONValue {
        .schema([
            ("query", "string", "Regular expression to search for in file contents. Omit to only list files matching glob."),
            ("glob", "string", "File-name pattern such as *.swift or src/**/*.ts. Optional."),
            ("path", "string", "Folder (or file) to search. Default: the working directory."),
        ], required: [])
    }

    func preview(_ args: JSONValue) -> String {
        let q = args.string("query") ?? ""
        let g = args.string("glob") ?? ""
        if !q.isEmpty { return "Search files for “\(q.prefix(60))”" + (g.isEmpty ? "" : " in \(g)") }
        return "Find files matching \(g.isEmpty ? "?" : g)"
    }

    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        var query = args.string("query")?.trimmingCharacters(in: .newlines)
        if query?.isEmpty == true { query = nil }
        var glob = args.string("glob")?.trimmingCharacters(in: .whitespaces)
        if glob?.isEmpty == true { glob = nil }
        if query == nil && glob == nil {
            throw ToolError("Give `query` (text/regex to find inside files) and/or `glob` (file-name pattern like *.swift). To see a folder's contents use list_dir.")
        }
        let raw = pathArg(args) ?? "."
        let root = ctx.resolve(raw)
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw ToolError("Path not found: \(raw). Use list_dir to check the folder name.")
        }
        let globRe = glob.flatMap { globToRegex($0) }
        let globHasSlash = glob?.contains("/") ?? false

        var regex: NSRegularExpression?
        var literalFallback = false
        if let q = query {
            regex = try? NSRegularExpression(pattern: q, options: [.caseInsensitive])
            if regex == nil {
                regex = try? NSRegularExpression(pattern: NSRegularExpression.escapedPattern(for: q), options: [.caseInsensitive])
                literalFallback = true
            }
        }

        let result = Self.search(root: root, ctx: ctx, regex: regex, globRe: globRe, globHasSlash: globHasSlash,
                                 matchCap: 100, fileCap: 300)
        var out = ""
        if query != nil {
            out = result.lines.isEmpty
                ? "No matches for “\(query!)”\(glob != nil ? " in files matching \(glob!)" : "") under \(displayPath(root, ctx)) (searched \(result.filesScanned) files)."
                : result.lines.joined(separator: "\n")
            if literalFallback { out = "(Query is not a valid regular expression; searched it as literal text.)\n" + out }
            if result.capped { out += "\n… [stopped at 100 matches. Use a more specific query, glob or path.]" }
        } else {
            out = result.lines.isEmpty
                ? "No files match \(glob!) under \(displayPath(root, ctx))."
                : "\(result.lines.count)\(result.capped ? "+" : "") file(s) matching \(glob!):\n" + result.lines.joined(separator: "\n")
            if result.capped { out += "\n… [stopped at 300 files. Narrow the glob or path.]" }
        }
        return ToolOutput(out.clipped(20_000))
    }

    private static func search(root: URL, ctx: ToolContext, regex: NSRegularExpression?, globRe: NSRegularExpression?,
                               globHasSlash: Bool, matchCap: Int, fileCap: Int) -> (lines: [String], capped: Bool, filesScanned: Int) {
        let fm = FileManager.default
        var lines: [String] = []
        var capped = false
        var scanned = 0
        let rootPath = root.standardizedFileURL.path

        func rel(_ u: URL) -> String {
            let p = u.standardizedFileURL.path
            if p == rootPath { return u.lastPathComponent }
            return p.hasPrefix(rootPath + "/") ? String(p.dropFirst(rootPath.count + 1)) : p
        }
        func nameMatches(_ u: URL) -> Bool {
            guard let re = globRe else { return true }
            let target = globHasSlash ? rel(u) : u.lastPathComponent
            return re.firstMatch(in: target, range: NSRange(target.startIndex..., in: target)) != nil
        }
        func searchContent(_ u: URL, size: Int) {
            guard let re = regex, size <= 2_000_000, let data = try? Data(contentsOf: u, options: .mappedIfSafe) else { return }
            if data.prefix(8192).contains(0) { return }
            scanned += 1
            let text = String(decoding: data, as: UTF8.self)
            let r = rel(u)
            var n = 0
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                n += 1
                let s = String(line)
                if re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil {
                    var t = s.trimmingCharacters(in: .whitespaces)
                    if t.count > 200 { t = String(t.prefix(200)) + "…" }
                    lines.append("\(r):\(n): \(t)")
                    if lines.count >= matchCap { capped = true; return }
                }
            }
        }

        var isDir: ObjCBool = false
        fm.fileExists(atPath: root.path, isDirectory: &isDir)
        if !isDir.boolValue {
            let size = ((try? fm.attributesOfItem(atPath: root.path))?[.size] as? NSNumber)?.intValue ?? 0
            if regex != nil { searchContent(root, size: size) } else if nameMatches(root) { lines.append(rel(root)) }
            return (lines, capped, scanned)
        }

        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return ([], false, 0)
        }
        while let u = en.nextObject() as? URL {
            if Task.isCancelled { break }
            let v = try? u.resourceValues(forKeys: Set(keys))
            if v?.isDirectory == true {
                if skippedDirNames.contains(u.lastPathComponent) { en.skipDescendants() }
                continue
            }
            guard v?.isRegularFile == true, nameMatches(u) else { continue }
            if regex != nil {
                searchContent(u, size: v?.fileSize ?? 0)
                if capped { break }
            } else {
                lines.append(rel(u))
                if lines.count >= fileCap { capped = true; break }
            }
        }
        if regex == nil { lines.sort() }
        return (lines, capped, scanned)
    }
}
