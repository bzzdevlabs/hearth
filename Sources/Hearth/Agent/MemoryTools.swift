import Foundation

/// The model's way into the memory files. They are not "writes" for the permission prompt (they touch only
/// Hearth's own folder, and asking before every note would make them useless), but read-only sessions refuse
/// the two that change something; see `Permissions.decide`.
enum MemoryTools {
    static let remember = "remember"
    static let recall = "recall"
    static let forget = "forget"
    static let names: Set<String> = [remember, recall, forget]
    static let writers: Set<String> = [remember, forget]

    static let all: [AgentTool] = [RememberTool(), RecallTool(), ForgetTool()]

    /// "project" or "global"; a missing scope for a save means global.
    fileprivate static func scope(_ args: JSONValue, _ ctx: ToolContext) throws -> MemoryScope {
        switch (args.string("scope") ?? "global").trimmingCharacters(in: .whitespaces).lowercased() {
        case "global": return .global
        case "project":
            guard let id = ctx.projectID else { throw ToolError("This session has no project. Use scope \"global\" instead.") }
            return .project(id)
        default: throw ToolError("scope must be \"project\" or \"global\".")
        }
    }

    fileprivate static let scopeProperty: JSONValue = ["type": "string", "enum": ["project", "global"], "description": "project = this project only; global = every session."]
}

struct RememberTool: AgentTool {
    let name = MemoryTools.remember
    let summary = "Save a lasting fact for future sessions. Saving a name that exists replaces it."
    let risk = ToolRisk.safe
    let group = ToolGroup.tasks
    var parameters: JSONValue {
        ["type": "object", "properties": [
            "scope": MemoryTools.scopeProperty,
            "name": ["type": "string", "description": "Short title, up to 60 characters."],
            "description": ["type": "string", "description": "One line, up to 150 characters."],
            "content": ["type": "string", "description": "The fact, up to 4000 characters."],
        ], "required": ["scope", "name", "description", "content"]]
    }
    func preview(_ args: JSONValue) -> String { "Remember “\(args.string("name") ?? "")”" }
    func label(_ args: JSONValue) -> String? { "Remembered \(args.string("name") ?? "")" }
    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let scope = try MemoryTools.scope(args, ctx)
        let name = args.string("name") ?? ""
        let saved = try await MainActor.run {
            try MemoryStore.shared.save(scope: scope, name: name, description: args.string("description") ?? "", body: args.string("content") ?? args.string("body") ?? "")
        }
        return ToolOutput("Saved “\(saved.name)” (\(scope == .global ? "global" : "project")).", label: "Remembered \(saved.name)")
    }
}

struct RecallTool: AgentTool {
    let name = MemoryTools.recall
    let summary = "Read a saved memory listed in your instructions, in full."
    let risk = ToolRisk.safe
    let group = ToolGroup.tasks
    var parameters: JSONValue {
        ["type": "object", "properties": ["name": ["type": "string", "description": "Name of the memory, as listed."]], "required": ["name"]]
    }
    func preview(_ args: JSONValue) -> String { "Recall “\(args.string("name") ?? "")”" }
    func label(_ args: JSONValue) -> String? { "Recalled \(args.string("name") ?? "")" }
    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let wanted = args.string("name") ?? ""
        let found: Memory? = await MainActor.run {
            let store = MemoryStore.shared
            if let id = ctx.projectID, let m = store.find(wanted, in: .project(id)) { return m }
            return store.find(wanted, in: .global)
        }
        guard let found else {
            let known = await MainActor.run { () -> [String] in
                let store = MemoryStore.shared
                return (ctx.projectID.map { store.list(.project($0)) } ?? []).map(\.name) + store.list(.global).map(\.name)
            }
            throw ToolError("No memory named “\(wanted)”." + (known.isEmpty ? " Nothing is saved yet." : " Saved: \(known.joined(separator: ", "))."))
        }
        return ToolOutput("# \(found.name)\n\(found.body)")
    }
}

struct ForgetTool: AgentTool {
    let name = MemoryTools.forget
    let summary = "Delete a saved memory that is wrong or no longer true."
    let risk = ToolRisk.safe
    let group = ToolGroup.tasks
    var parameters: JSONValue {
        ["type": "object", "properties": [
            "scope": MemoryTools.scopeProperty,
            "name": ["type": "string", "description": "Name of the memory, as listed."],
        ], "required": ["scope", "name"]]
    }
    func preview(_ args: JSONValue) -> String { "Forget “\(args.string("name") ?? "")”" }
    func label(_ args: JSONValue) -> String? { "Forgot \(args.string("name") ?? "")" }
    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        let scope = try MemoryTools.scope(args, ctx)
        let wanted = args.string("name") ?? ""
        let removed: String? = await MainActor.run {
            guard let m = MemoryStore.shared.find(wanted, in: scope) else { return nil }
            return MemoryStore.shared.delete(m) ? m.name : nil
        }
        guard let removed else { throw ToolError("No memory named “\(wanted)” in that scope.") }
        return ToolOutput("Deleted “\(removed)”.", label: "Forgot \(removed)")
    }
}
