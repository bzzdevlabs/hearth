import Foundation

/// The model's way to read a skill of an installed plugin. Offered only while an enabled plugin has a skill,
/// and not to subagents (see `ToolRegistry.tools(for:)` and `runSubagent`).
enum PluginTools {
    static let readSkill = "read_skill"
    static let names: Set<String> = [readSkill]
    static let all: [AgentTool] = [ReadSkillTool()]
}

struct ReadSkillTool: AgentTool {
    let name = PluginTools.readSkill
    let summary = "Read a skill listed in your instructions, in full."
    let risk = ToolRisk.safe
    let group = ToolGroup.tasks
    var parameters: JSONValue {
        ["type": "object", "properties": ["name": ["type": "string", "description": "Name of the skill, as listed."]], "required": ["name"]]
    }
    func preview(_ args: JSONValue) -> String { "Read skill \(args.string("name") ?? "")" }
    func label(_ args: JSONValue) -> String? { "Read skill \(args.string("name") ?? "")" }
    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let wanted = args.string("name") ?? ""
        let result: Result<String, PluginError> = await MainActor.run {
            Result { try PluginStore.shared.skillText(wanted) }.mapError { $0 as? PluginError ?? PluginError($0.localizedDescription) }
        }
        switch result {
        case .success(let text): return ToolOutput(text)
        case .failure(let e): throw ToolError(e.message)
        }
    }
}
