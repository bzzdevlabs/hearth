import Foundation

enum Role: String, Codable { case system, user, assistant, tool }

enum ToolCallStatus: String, Codable { case pending, awaitingApproval, running, done, failed, denied }

/// HTML widget rendered inline in the transcript (sandboxed web view).
struct WidgetPayload: Codable, Hashable {
    var title: String
    var html: String
}

struct ToolCall: Identifiable, Codable, Hashable {
    var id: String
    var name: String
    var arguments: JSONValue
    var status: ToolCallStatus = .pending
    var result: String?
    var preview: String?
    /// Plain-words name of the step (command description, or what a web lookup found).
    var label: String?
    var widget: WidgetPayload?
    var startedAt: Date?
    var finishedAt: Date?

    var duration: TimeInterval? {
        guard let s = startedAt, let f = finishedAt else { return nil }
        return f.timeIntervalSince(s)
    }
}

struct GenStats: Codable, Hashable {
    var promptTokens: Int = 0
    var outputTokens: Int = 0
    var evalSeconds: Double = 0
    var totalSeconds: Double = 0
    var tokensPerSecond: Double { evalSeconds > 0 ? Double(outputTokens) / evalSeconds : 0 }
}

struct ChatMessage: Identifiable, Codable, Hashable {
    var id = UUID()
    var role: Role
    var content: String = ""
    var thinking: String = ""
    var toolCalls: [ToolCall] = []
    /// For role == .tool
    var toolName: String?
    var toolCallID: String?
    /// Base64-encoded images (no data: prefix).
    var images: [String] = []
    /// Absolute paths of files and folders the user attached (folders end in "/"). Optional so that
    /// sessions saved before attachments existed still load.
    var attachments: [String]?
    /// Text the app adds to this message when it is sent to the model (the playbooks chosen for the request).
    /// Optional so that older saved sessions still decode.
    var appNote: String?
    var createdAt = Date()
    var stats: GenStats?
    var isError = false
    /// Sent to the model but not shown in the transcript (e.g. compaction summaries).
    var hidden = false
}

/// Reasoning effort requested from the model. Mapped onto Ollama's `think` parameter
/// according to what the model advertises in /api/show.
enum Effort: String, Codable, CaseIterable, Identifiable {
    case off, low, medium, high
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "No reasoning"
        case .low: return "Low"
        case .medium: return "Medium"
        case .high: return "High"
        }
    }
}

/// One entry of the agent's task list (shown in the Tasks pane).
struct TaskItem: Identifiable, Codable, Hashable {
    enum Status: String, Codable { case pending, inProgress = "in_progress", completed }
    var id = UUID()
    var title: String
    var status: Status = .pending
}
