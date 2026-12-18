import Foundation

/// Tools that act on the session itself (task list, widgets, subagents). Their `run` is never
/// called: the engine intercepts them by name because they need the session.
struct InternalTool: AgentTool {
    let name: String
    let summary: String
    let parameters: JSONValue
    let risk: ToolRisk = .safe
    let group: ToolGroup
    let previewer: (JSONValue) -> String

    func preview(_ args: JSONValue) -> String { previewer(args) }
    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        throw ToolError("\(name) is handled by the session.")
    }
}

enum InternalTools {
    static let updateTasks = "update_tasks"
    static let showWidget = "show_widget"
    static let delegate = "delegate"

    static let all: [AgentTool] = [
        InternalTool(
            name: updateTasks,
            summary: "Create or update your task list for a multi-step job. Send the COMPLETE list every time, in order, with each task's status. Use it when work has 3 or more steps; mark exactly one task in_progress and mark tasks completed as soon as they are done.",
            parameters: [
                "type": "object",
                "properties": [
                    "tasks": [
                        "type": "array",
                        "description": "The full task list.",
                        "items": [
                            "type": "object",
                            "properties": [
                                "title": ["type": "string", "description": "Short imperative phrase."],
                                "status": ["type": "string", "enum": ["pending", "in_progress", "completed"]],
                            ],
                            "required": ["title", "status"],
                        ],
                    ],
                ],
                "required": ["tasks"],
            ],
            group: .tasks,
            previewer: { args in
                let n = InternalTools.parseTasks(args).count
                return "Update task list (\(n) task\(n == 1 ? "" : "s"))"
            }),
        InternalTool(
            name: showWidget,
            summary: "Show the user a visual widget inline in the chat: a chart, table, diagram, dashboard, form or small interactive tool. Provide a self-contained HTML fragment (inline <style>, <script> and SVG allowed; no external files needed). CSS variables available: --fg, --muted, --bg, --card, --border, --accent. In scripts, sendPrompt('text') puts a follow-up message in the user's message box.",
            parameters: [
                "type": "object",
                "properties": [
                    "title": ["type": "string", "description": "Short title shown above the widget."],
                    "html": ["type": "string", "description": "HTML fragment for the widget body (no <html> or <body> tags)."],
                ],
                "required": ["title", "html"],
            ],
            group: .widgets,
            previewer: { args in "Show widget “\(args.string("title") ?? "Untitled")”" }),
        InternalTool(
            name: delegate,
            summary: "Hand a self-contained subtask to a subagent that works in its own fresh context with the same tools, and get back its final report. Use for independent research or exploration that would otherwise fill this conversation (reading many files, several web searches). The subagent cannot see this conversation: put every detail it needs in the prompt. Several delegate calls in one turn run side by side.",
            parameters: [
                "type": "object",
                "properties": [
                    "description": ["type": "string", "description": "3-6 word label for the subtask."],
                    "prompt": ["type": "string", "description": "Complete instructions: the goal, what is already known, where to look, and what to report back."],
                ],
                "required": ["description", "prompt"],
            ],
            group: .agents,
            previewer: { args in "Delegate: \(args.string("description") ?? "subtask")" }),
    ]

    /// Lenient parsing: small models send the list as a JSON string, or items as bare strings.
    static func parseTasks(_ args: JSONValue) -> [TaskItem] {
        var raw = args["tasks"] ?? args["items"] ?? args["todos"] ?? .null
        if case .string(let s) = raw, let parsed = JSONValue.parse(s) { raw = parsed }
        guard let items = raw.arrayValue else { return [] }
        return items.compactMap { item in
            if case .string(let s) = item {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return t.isEmpty ? nil : TaskItem(title: t)
            }
            guard let title = (item.string("title") ?? item.string("content") ?? item.string("task") ?? item.string("name"))?
                .trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
            let s = (item.string("status") ?? "pending").lowercased().replacingOccurrences(of: "-", with: "_")
            let status: TaskItem.Status
            switch s {
            case "completed", "done", "complete", "finished": status = .completed
            case "in_progress", "inprogress", "active", "running", "doing": status = .inProgress
            default: status = .pending
            }
            return TaskItem(title: title, status: status)
        }
    }
}

enum ToolRegistry {
    static let all: [AgentTool] = FileTools.all + ShellTools.all + WebTools.all + BrowserTools.all + InternalTools.all + [ReadPlaybookTool()] + MemoryTools.all + PluginTools.all
    private static let byName: [String: AgentTool] = Dictionary(all.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })

    static func find(_ name: String) -> AgentTool? { byName[name] }

    /// The tools of a group for the pickers; the plugin tool is left out while no enabled plugin has a skill.
    @MainActor
    static func tools(in group: ToolGroup) -> [AgentTool] {
        let skills = PluginStore.shared.hasSkills
        return all.filter { $0.group == group && (skills || !PluginTools.names.contains($0.name)) }
    }

    @MainActor
    static func tools(for session: Session) -> [AgentTool] {
        let offline = AppSettings.shared.v.offline
        let memory = AppSettings.shared.v.memoryEnabled
        let skills = PluginStore.shared.hasSkills
        let builtIn = all.filter {
            session.enabledGroups.contains($0.group) && !session.disabledTools.contains($0.name)
                && !(offline && $0.group == .web) && !(!memory && MemoryTools.names.contains($0.name)) && !(!skills && PluginTools.names.contains($0.name))
        }
        // Tools of running MCP servers: offered while their plugin is enabled, whatever the stored groups say.
        return builtIn + MCPManager.shared.agentTools(disabled: session.disabledTools)
    }
}
