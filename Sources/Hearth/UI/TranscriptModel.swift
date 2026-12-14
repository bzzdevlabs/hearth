import Foundation

/// One row of the transcript, derived from the session's messages.
///
/// Consecutive tool calls of an assistant turn (across several model steps, as long as no text
/// to the user comes between them) form one `.steps` row; the reasoning of those intermediate
/// steps goes into the group too.
enum TranscriptEntry: Identifiable, Equatable {
    case user(ChatMessage)
    /// Reasoning and text of one assistant message (its tool calls are in the following `.steps`).
    case assistant(ChatMessage)
    case steps(StepGroup)

    var id: String {
        switch self {
        case .user(let m): return m.id.uuidString
        case .assistant(let m): return m.id.uuidString
        case .steps(let g): return g.id
        }
    }
}

struct StepGroup: Equatable, Identifiable {
    enum Part: Equatable, Identifiable {
        case thought(id: String, text: String)
        case call(id: String, ToolCall)
        var id: String {
            switch self {
            case .thought(let id, _): return id
            case .call(let id, _): return id
            }
        }
    }

    /// "s-" + id of the first message that contributed; stable while the turn streams and after.
    let id: String
    var parts: [Part] = []

    var calls: [ToolCall] {
        parts.compactMap { if case .call(_, let c) = $0 { return c } else { return nil } }
    }
}

enum TranscriptBuilder {
    static func isVisible(_ m: ChatMessage) -> Bool {
        !m.hidden && m.role != .tool && m.role != .system
    }

    static func hasText(_ m: ChatMessage) -> Bool {
        !m.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Build the rows for a run of messages. A message with reasoning but no text and no calls
    /// (for example one still streaming) is its own row.
    static func build<C: Collection>(_ messages: C) -> [TranscriptEntry] where C.Element == ChatMessage {
        var out: [TranscriptEntry] = []
        var group: StepGroup?
        func flush() {
            if let g = group, !g.parts.isEmpty { out.append(.steps(g)) }
            group = nil
        }
        func addCalls(_ m: ChatMessage) {
            for (i, c) in m.toolCalls.enumerated() {
                group?.parts.append(.call(id: "\(m.id.uuidString)-\(i)", c))
            }
        }
        for m in messages where isVisible(m) {
            if m.role == .user {
                flush()
                out.append(.user(m))
                continue
            }
            let thinking = m.thinking.trimmingCharacters(in: .whitespacesAndNewlines)
            if hasText(m) || m.toolCalls.isEmpty {
                flush()
                if hasText(m) || !thinking.isEmpty { out.append(.assistant(m)) }
                if !m.toolCalls.isEmpty {
                    group = StepGroup(id: "s-" + m.id.uuidString)
                    addCalls(m)
                }
            } else {
                if group == nil { group = StepGroup(id: "s-" + m.id.uuidString) }
                if !thinking.isEmpty { group?.parts.append(.thought(id: "t-" + m.id.uuidString, text: thinking)) }
                addCalls(m)
            }
        }
        flush()
        return out
    }

    /// Index where the trailing, still-open step group starts (messages from there on are shown by
    /// the live row while the turn runs, so the group does not split in two when a step completes).
    static func openTailStart(_ messages: [ChatMessage]) -> Int {
        var i = messages.count
        while i > 0 {
            let m = messages[i - 1]
            if !isVisible(m) { i -= 1; continue }
            if m.role == .assistant, !m.toolCalls.isEmpty {
                i -= 1
                if hasText(m) { break }   // its text starts the group
                continue
            }
            break
        }
        // Do not start the tail on invisible messages.
        while i < messages.count, !isVisible(messages[i]) { i += 1 }
        return i
    }
}

// MARK: - Summaries

enum StepSummary {
    /// "Ran 3 commands, read 2 files".
    static func text(_ calls: [ToolCall]) -> String {
        var order: [String] = []
        var counts: [String: Int] = [:]
        for c in calls {
            let k = kind(c.name)
            if counts[k] == nil { order.append(k) }
            counts[k, default: 0] += 1
        }
        let parts = order.map { phrase($0, counts[$0] ?? 0) }
        guard let first = parts.first else { return "" }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + parts.dropFirst()).joined(separator: ", ")
    }

    private static func kind(_ name: String) -> String {
        if name.hasPrefix("browser_") { return "browser" }
        return name
    }

    private static func plural(_ n: Int, _ one: String, _ many: String) -> String {
        n == 1 ? "1 \(one)" : "\(n) \(many)"
    }

    private static func phrase(_ kind: String, _ n: Int) -> String {
        switch kind {
        case "run_command": return "ran " + plural(n, "command", "commands")
        case "read_file": return "read " + plural(n, "file", "files")
        case "write_file": return "wrote " + plural(n, "file", "files")
        case "edit_file": return "edited " + plural(n, "file", "files")
        case "list_dir": return "listed " + plural(n, "folder", "folders")
        case "search_files": return n == 1 ? "searched files" : "searched files \(n) times"
        case "web_search": return n == 1 ? "searched the web" : "searched the web \(n) times"
        case "web_fetch": return "read " + plural(n, "web page", "web pages")
        case "browser": return "took " + plural(n, "browser step", "browser steps")
        case "update_tasks": return "updated the task list"
        case "show_widget": return "showed " + plural(n, "widget", "widgets")
        case "delegate": return "ran " + plural(n, "subagent", "subagents")
        default: return "used \(kind)" + (n > 1 ? " \(n) times" : "")
        }
    }

    static func title(_ c: ToolCall) -> String {
        c.label ?? c.preview ?? c.name
    }

    static func duration(_ d: TimeInterval) -> String {
        if d < 10 { return String(format: "%.1f s", d) }
        if d < 60 { return String(format: "%.0f s", d) }
        return "\(Int(d) / 60) min \(Int(d) % 60) s"
    }
}

// MARK: - File writes

/// What a `write_file` / `edit_file` call did, for chips and the artifacts pane.
struct FileChange: Equatable {
    var rawPath: String
    var created: Bool
    var isEdit: Bool
    var added: Int
    var removed: Int

    static func pathArg(_ args: JSONValue) -> String? {
        for k in ["path", "file_path", "filepath", "file", "filename"] {
            if let s = args.string(k)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        return nil
    }

    static func lines(_ s: String?) -> Int {
        guard let s, !s.isEmpty else { return 0 }
        var n = 1
        for u in s.utf8 where u == 10 { n += 1 }
        if s.hasSuffix("\n") { n -= 1 }
        return n
    }

    /// nil unless the call is a successful file write or edit.
    init?(_ call: ToolCall) {
        guard call.name == "write_file" || call.name == "edit_file", call.status == .done,
              let raw = Self.pathArg(call.arguments) else { return nil }
        rawPath = raw
        isEdit = call.name == "edit_file"
        if isEdit {
            created = false
            added = Self.lines(call.arguments.string("new_text"))
            removed = Self.lines(call.arguments.string("old_text"))
        } else {
            created = call.result?.hasPrefix("Created") ?? true
            added = Self.lines(call.arguments.string("content"))
            removed = 0
        }
    }

    /// Same rule as the tools' `ToolContext.resolve`.
    static func resolve(_ raw: String, in workingDirectory: URL) -> URL {
        let p = (raw as NSString).expandingTildeInPath
        if p.hasPrefix("/") { return URL(fileURLWithPath: p).standardizedFileURL }
        return workingDirectory.appendingPathComponent(p).standardizedFileURL
    }

    var verb: String { isEdit ? "Edited" : created ? "Created" : "Wrote" }
    var fileName: String { (rawPath as NSString).lastPathComponent }
}
