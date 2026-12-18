import Foundation

/// How much the agent may do without asking. Ordered from most to least restrictive.
enum PermissionMode: String, Codable, CaseIterable, Identifiable, Comparable {
    case readOnly, ask, acceptEdits, auto
    var id: String { rawValue }

    var label: String {
        switch self {
        case .readOnly: return "Read-only"
        case .ask: return "Ask"
        case .acceptEdits: return "Accept edits"
        case .auto: return "Autonomous"
        }
    }

    var detail: String {
        switch self {
        case .readOnly: return "Reads files freely, asks before web and browser use, never writes or runs commands."
        case .ask: return "Reads freely, asks before writing, running commands, web or browser use."
        case .acceptEdits: return "Edits files in the working folder and uses web and browser freely; asks before running commands."
        case .auto: return "Runs every tool without asking."
        }
    }

    var symbol: String {
        switch self {
        case .readOnly: return "eye"
        case .ask: return "hand.raised"
        case .acceptEdits: return "pencil"
        case .auto: return "bolt"
        }
    }

    private var rank: Int { PermissionMode.allCases.firstIndex(of: self)! }
    static func < (a: PermissionMode, b: PermissionMode) -> Bool { a.rank < b.rank }
}

/// Global per-tool override, set in Settings.
enum ToolRule: String, Codable, CaseIterable, Identifiable {
    case followMode, alwaysAllow, alwaysAsk, never
    var id: String { rawValue }
    var label: String {
        switch self {
        case .followMode: return "Follow mode"
        case .alwaysAllow: return "Always allow"
        case .alwaysAsk: return "Always ask"
        case .never: return "Never"
        }
    }
}

enum PermissionDecision: Equatable {
    case allow
    case ask
    case deny(String)
}

enum ApprovalDecision {
    case allowOnce
    case allowAlways
    case deny
}

enum Permissions {
    /// - Parameters:
    ///   - mode: the session's mode, already capped by the model's maximum autonomy.
    ///   - sessionAllowed: the user chose "Always allow" for this tool in this session.
    static func decide(tool: String, risk: ToolRisk, mode: PermissionMode, rule: ToolRule, sessionAllowed: Bool) -> PermissionDecision {
        switch rule {
        case .never: return .deny("The user has disabled the tool \(tool) in Settings.")
        case .alwaysAsk: return .ask
        case .alwaysAllow: return .allow
        case .followMode: break
        }
        // Memory tools count as safe everywhere except read-only, where changing anything is refused like a write.
        if mode == .readOnly, MemoryTools.writers.contains(tool) {
            return .deny("The session is in read-only mode: \(tool) is not allowed. Tell the user what you would have saved instead.")
        }
        if risk == .safe || risk == .read { return .allow }
        if mode == .readOnly, risk == .write || risk == .execute {
            return .deny("The session is in read-only mode: \(tool) is not allowed. Explain what you would do instead of doing it.")
        }
        if sessionAllowed { return .allow }
        switch mode {
        case .readOnly, .ask: return .ask
        case .acceptEdits: return risk == .execute ? .ask : .allow
        case .auto: return .allow
        }
    }
}
