import Foundation
import Observation

/// Runs the local (stdio) MCP servers of enabled plugins and turns their tools into `AgentTool`s.
///
/// Servers start lazily: the first session run after a plugin is enabled starts them (`prepare`), never the
/// app launch. A server that stops is started again on its next use, at most `maxRestarts` times per app run,
/// so a broken one does not slow every request down. Servers stop when the app quits and when their plugin is
/// disabled or uninstalled (`keepOnly`, called on every plugin reload).
@MainActor
@Observable
final class MCPManager {
    static let shared = MCPManager()

    enum Status: Equatable {
        case notStarted, starting, running
        case failed(String)
    }

    struct Entry {
        var server: PluginMCPServer
        var status: Status = .notStarted
        var tools: [MCPConnection.Tool] = []
        var connection: MCPConnection?
        /// Starts so far in this app run, the first included.
        var starts = 0
    }

    nonisolated static let maxRestarts = 3
    nonisolated static let maxToolsPerSession = 40
    nonisolated static let maxDescription = 300
    nonisolated static let maxResult = 20_000

    private(set) var entries: [String: Entry] = [:]
    @ObservationIgnored private var starting: [String: Task<Void, Never>] = [:]
    /// Which servers each session's runs asked for, for the --report file.
    @ObservationIgnored private var usedBy: [UUID: Set<String>] = [:]

    private init() {}

    static func key(_ s: PluginMCPServer) -> String { "\(s.plugin)/\(s.name)" }

    // MARK: Starting and stopping

    /// Starts the enabled stdio servers that are not running yet and waits for them (each within its start
    /// timeout). Returns at once when no plugin has one, so without MCP servers nothing changes.
    func prepare(sessionID: UUID) async {
        let servers = PluginStore.shared.enabledMCPServers.filter { $0.kind == .stdio }
        guard !servers.isEmpty else { return }
        usedBy[sessionID, default: []].formUnion(servers.map(Self.key))
        await withTaskGroup(of: Void.self) { group in
            for s in servers { group.addTask { await self.ensureStarted(s) } }
        }
    }

    private func ensureStarted(_ s: PluginMCPServer) async {
        let key = Self.key(s)
        if let task = starting[key] { return await task.value }
        var e = entries[key] ?? Entry(server: s)
        if e.server != s {
            // The plugin was updated: its server may run something else now.
            e.connection?.stop()
            e = Entry(server: s, starts: e.starts)
        }
        if e.status == .running, e.connection?.isRunning == true { return }
        guard e.starts <= Self.maxRestarts else { return }
        e.starts += 1
        e.status = .starting
        let conn = MCPConnection(name: s.name, command: s.command, args: s.args, env: s.env, clientVersion: Updater.currentVersion)
        conn.onExit = { [weak self] reason in
            Task { @MainActor in self?.exited(key, conn, reason) }
        }
        e.connection = conn
        entries[key] = e
        let task = Task { @MainActor in
            do {
                let tools = try await conn.start()
                guard self.entries[key]?.connection === conn else { return conn.stop() }
                self.entries[key]?.tools = tools
                self.entries[key]?.status = .running
            } catch {
                guard self.entries[key]?.connection === conn else { return }
                self.entries[key]?.connection = nil
                self.entries[key]?.status = .failed(error.localizedDescription)
            }
        }
        starting[key] = task
        await task.value
        starting[key] = nil
    }

    private func exited(_ key: String, _ conn: MCPConnection, _ reason: String) {
        guard entries[key]?.connection === conn else { return }
        entries[key]?.connection = nil
        entries[key]?.status = .failed(reason)
    }

    /// Stops and forgets the servers that are no longer in `servers` (their plugin was disabled, uninstalled or
    /// changed). Cheap when nothing was ever started.
    func keepOnly(_ servers: @autoclosure () -> [PluginMCPServer]) {
        guard !entries.isEmpty else { return }
        let wanted = Dictionary(servers().map { (Self.key($0), $0) }, uniquingKeysWith: { a, _ in a })
        for (key, e) in entries where wanted[key] != e.server {
            e.connection?.stop()
            entries[key] = nil
        }
    }

    func stopAll() {
        for e in entries.values { e.connection?.stop() }
    }

    // MARK: Calling

    func call(serverKey: String, tool: String, arguments: JSONValue) async throws -> JSONValue {
        guard let s = entries[serverKey]?.server else { throw ToolError("This MCP server is no longer enabled.") }
        if entries[serverKey]?.connection?.isRunning != true { await ensureStarted(s) }
        guard let conn = entries[serverKey]?.connection, conn.isRunning else {
            if case .failed(let why) = entries[serverKey]?.status { throw ToolError(why) }
            throw ToolError("The MCP server \(s.name) is not running.")
        }
        return try await conn.callTool(tool, arguments: arguments)
    }

    // MARK: What sessions and views see

    /// The tools of the running servers, minus the ones switched off in the session, at most `maxToolsPerSession`.
    func agentTools(disabled: Set<String>) -> [AgentTool] {
        var out: [AgentTool] = []
        var names = Set<String>()
        for key in entries.keys.sorted() {
            guard let e = entries[key], e.status == .running else { continue }
            for t in e.tools {
                let tool = MCPAgentTool(serverKey: key, server: e.server.name, tool: t)
                // Two servers or two tools may clean up to the same name: the first one keeps it.
                guard names.insert(tool.name).inserted, !disabled.contains(tool.name) else { continue }
                out.append(tool)
            }
        }
        return Array(out.prefix(Self.maxToolsPerSession))
    }

    /// Every tool of the running servers, for the pickers (no session filter, no cap).
    var allAgentTools: [AgentTool] {
        var names = Set<String>()
        return entries.keys.sorted().flatMap { key -> [AgentTool] in
            guard let e = entries[key], e.status == .running else { return [] }
            return e.tools.map { MCPAgentTool(serverKey: key, server: e.server.name, tool: $0) }.filter { names.insert($0.name).inserted }
        }
    }

    func status(for s: PluginMCPServer) -> String {
        guard s.kind == .stdio else { return "Not supported yet (only local stdio servers)" }
        guard let e = entries[Self.key(s)], e.server == s else { return "Not started" }
        switch e.status {
        case .notStarted: return "Not started"
        case .starting: return "Starting…"
        case .running:
            let n = "\(e.tools.count) tool\(e.tools.count == 1 ? "" : "s")"
            // Stopped after a call timed out: it starts again on the next call.
            return e.connection?.isRunning == true ? "Running · \(n)" : "Stopped · \(n), starts again when used"
        case .failed(let why):
            return "Failed: \(why)" + (e.starts > Self.maxRestarts ? " Not restarted again until Hearth is relaunched." : "")
        }
    }

    func toolNames(for s: PluginMCPServer) -> [String] {
        guard let e = entries[Self.key(s)], e.server == s else { return [] }
        return e.tools.map(\.name)
    }

    /// Said in the Plugins tab when the running servers offer more tools than a session gets.
    var overLimitNote: String? {
        let total = allAgentTools.count
        return total > Self.maxToolsPerSession
            ? "The servers offer \(total) tools; a session gets the first \(Self.maxToolsPerSession) that are switched on, the rest are left out."
            : nil
    }

    /// The servers a session's runs used, for the --report file.
    func report(for sessionID: UUID) -> [[String: Any]] {
        (usedBy[sessionID] ?? []).sorted().compactMap { key in
            guard let e = entries[key] else { return nil }
            return ["server": e.server.name, "plugin": e.server.plugin, "tools": e.tools.map(\.name), "status": status(for: e.server)]
        }
    }
}

/// One tool of an MCP server, offered to the model as `mcp__<server>__<tool>`.
///
/// What it does is up to the server, so it is treated like a command: refused in read-only mode, asked for in
/// "ask" and "accept edits", run in autonomous mode. `group` is never used to filter it: MCP tools are offered
/// while their plugin is enabled, whatever groups the session had when it was saved.
struct MCPAgentTool: AgentTool {
    let serverKey: String
    let server: String
    let tool: MCPConnection.Tool
    let name: String
    let summary: String
    let parameters: JSONValue
    let risk = ToolRisk.execute
    let group = ToolGroup.shell

    init(serverKey: String, server: String, tool: MCPConnection.Tool) {
        self.serverKey = serverKey
        self.server = server
        self.tool = tool
        name = Self.toolName(server: server, tool: tool.name)
        let d = tool.description.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        summary = d.isEmpty ? "\(tool.name) from the MCP server \(server)."
            : (d.count > MCPManager.maxDescription ? String(d.prefix(MCPManager.maxDescription - 1)) + "…" : d)
        // Passed through as the server gives it; only a schema that is not an object at all is replaced.
        if case .object(var o) = tool.inputSchema {
            if o["type"] == nil { o["type"] = "object" }
            parameters = .object(o)
        } else {
            parameters = ["type": "object", "properties": [:]]
        }
    }

    static func toolName(server: String, tool: String) -> String {
        func clean(_ s: String) -> String {
            String(s.unicodeScalars.map { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "-") ? Character($0) : "_" })
        }
        return String("mcp__\(clean(server))__\(clean(tool))".prefix(64))
    }

    func preview(_ args: JSONValue) -> String { "Run \(tool.name) on the MCP server \(server)" }

    func label(_ args: JSONValue) -> String? {
        let parts = (args.objectValue ?? [:]).sorted { $0.key < $1.key }.map { k, v in "\(k): \(v.stringValue ?? v.jsonString())" }
        let shown = parts.joined(separator: ", ")
        let short = shown.count > 60 ? String(shown.prefix(59)) + "…" : shown
        return "\(server): \(tool.name)" + (short.isEmpty ? "" : " (\(short))")
    }

    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let result = try await MCPManager.shared.call(serverKey: serverKey, tool: tool.name, arguments: args)
        var text = Self.text(of: result)
        if text.isEmpty { text = "(no output)" }
        return ToolOutput(text.clipped(MCPManager.maxResult, note: "MCP result cut to \(MCPManager.maxResult) characters"),
                          isError: result.bool("isError") ?? false)
    }

    /// The text items of a result, joined; anything else in one line each.
    static func text(of result: JSONValue) -> String {
        let items = result["content"]?.arrayValue ?? []
        var parts: [String] = items.map { item in
            switch item.string("type") ?? "" {
            case "text": return item.string("text") ?? ""
            case "image": return "[image omitted]"
            case "audio": return "[audio omitted]"
            case "resource":
                if let t = item["resource"]?.string("text") { return t }
                return "[resource omitted: \(item["resource"]?.string("uri") ?? "binary")]"
            case "resource_link": return "[link: \(item.string("uri") ?? "")]"
            case let other: return "[\(other.isEmpty ? "unknown" : other) content omitted]"
            }
        }
        // A server may answer only with structured content.
        if parts.isEmpty, let s = result["structuredContent"], s != .null { parts = [s.jsonString()] }
        return parts.joined(separator: "\n")
    }
}
