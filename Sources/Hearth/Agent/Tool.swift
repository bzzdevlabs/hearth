import Foundation

/// What a tool can do to the machine. Drives permission decisions.
enum ToolRisk: String, Codable, CaseIterable {
    case safe      // no side effects outside the app (task list, widgets)
    case read      // reads local files
    case write     // creates / modifies files inside the working directory
    case execute   // runs commands, or writes outside the working directory
    case network   // talks to the internet
    case browser   // drives the integrated browser
}

/// Groups shown in the per-session tool picker.
enum ToolGroup: String, Codable, CaseIterable, Identifiable {
    case files, shell, web, browser, widgets, tasks, agents
    var id: String { rawValue }
    var label: String {
        switch self {
        case .files: return "Files"
        case .shell: return "Shell"
        case .web: return "Web"
        case .browser: return "Browser"
        case .widgets: return "Widgets"
        case .tasks: return "Task list"
        case .agents: return "Subagents"
        }
    }
    var symbol: String {
        switch self {
        case .files: return "doc.text"
        case .shell: return "terminal"
        case .web: return "globe"
        case .browser: return "safari"
        case .widgets: return "rectangle.3.group"
        case .tasks: return "checklist"
        case .agents: return "person.2"
        }
    }
}

struct ToolOutput {
    var text: String
    /// Base64 PNG/JPEG images to hand to vision-capable models.
    var images: [String] = []
    var widget: WidgetPayload? = nil
    var isError = false
    /// Short name for what the call turned out to do or find; replaces the generic title in the transcript.
    var label: String? = nil

    init(_ text: String, images: [String] = [], widget: WidgetPayload? = nil, isError: Bool = false, label: String? = nil) {
        self.text = text
        self.images = images
        self.widget = widget
        self.isError = isError
        self.label = label
    }
}

struct ToolError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Per-call context handed to tools.
struct ToolContext {
    let sessionID: UUID
    let workingDirectory: URL
    /// Lazily creates the session's integrated browser. Call on the main actor.
    let browser: @MainActor () -> BrowserController
    /// Small model that condenses web pages for this session; nil = hand over the page text as is.
    var helperModel: String? = nil
    /// The session's project, for tools whose data is kept per project.
    var projectID: UUID? = nil

    /// Resolve a model-supplied path: `~` expanded, relative paths against the working directory.
    func resolve(_ path: String) -> URL {
        let p = (path as NSString).expandingTildeInPath
        if p.hasPrefix("/") { return URL(fileURLWithPath: p).standardizedFileURL }
        return workingDirectory.appendingPathComponent(p).standardizedFileURL
    }

    func isInsideWorkingDirectory(_ url: URL) -> Bool {
        let root = Self.canonicalPath(workingDirectory)
        let p = Self.canonicalPath(url)
        return p == root || p.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }

    /// Real path with symlinks resolved through the deepest existing ancestor, so a file that does
    /// not exist yet still compares correctly (e.g. /tmp/x versus /private/tmp/x).
    static func canonicalPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var tail: [String] = []
        while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path) {
            tail.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var base = existing.path
        if let real = realpath(existing.path, nil) {
            base = String(cString: real)
            free(real)
        }
        return tail.reduce(base) { ($0 as NSString).appendingPathComponent($1) }
    }
}

protocol AgentTool {
    /// snake_case name the model calls.
    var name: String { get }
    /// Description sent to the model. One or two sentences; say when to use it.
    var summary: String { get }
    /// JSON schema (type: object) for the arguments.
    var parameters: JSONValue { get }
    var risk: ToolRisk { get }
    var group: ToolGroup { get }
    /// Short human-readable line for the permission prompt / tool card, e.g. "Run `ls -la`".
    func preview(_ args: JSONValue) -> String
    /// Plain-words name for this call when the model supplied one (e.g. the description of a command).
    /// Shown as the title of the step; the permission prompt always shows `preview`.
    func label(_ args: JSONValue) -> String?
    /// Risk for this specific call (e.g. a write outside the working directory escalates to .execute).
    func effectiveRisk(_ args: JSONValue, _ ctx: ToolContext) -> ToolRisk
    /// Execute. Throw `ToolError` for failures the model should see and can recover from.
    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput
}

extension AgentTool {
    func effectiveRisk(_ args: JSONValue, _ ctx: ToolContext) -> ToolRisk { risk }
    func preview(_ args: JSONValue) -> String { "\(name) \(args.jsonString())" }
    func label(_ args: JSONValue) -> String? { nil }
}

extension String {
    /// Keep tool output within a budget so one result cannot flood a small context window.
    func clipped(_ max: Int, note: String = "output truncated") -> String {
        guard count > max else { return self }
        let head = prefix(max * 3 / 4)
        let tail = suffix(max / 4)
        return "\(head)\n\n… [\(note): \(count - max) characters omitted] …\n\n\(tail)"
    }
}
