import Foundation
import Observation

enum SessionState: Equatable {
    case idle
    case running
    case waitingApproval
}

/// A tool call waiting for the user's decision.
struct PendingApproval: Identifiable {
    let id = UUID()
    let callID: String
    let toolName: String
    let preview: String
    let detail: String
    let risk: ToolRisk
    /// Set when the request comes from a subagent.
    let agentLabel: String?
    let resume: (ApprovalDecision) -> Void
}

/// A delegated subtask running in its own context.
@MainActor
@Observable
final class SubagentRun: Identifiable {
    enum Status: String { case running, done, failed, cancelled }
    let id = UUID()
    let label: String
    let prompt: String
    let model: String
    var status: Status = .running
    var activity = "Starting…"
    var steps = 0
    var toolCalls = 0
    var tokens = 0
    var result = ""
    let startedAt = Date()
    var finishedAt: Date?

    init(label: String, prompt: String, model: String) {
        self.label = label
        self.prompt = prompt
        self.model = model
    }
}

/// Persisted form of a session.
struct SessionData: Codable {
    var id = UUID()
    var title = "New session"
    var titleIsAuto = true
    var model = ""
    var effort: Effort = .low
    var permissionMode: PermissionMode = .ask
    var enabledGroups: [ToolGroup] = ToolGroup.allCases
    var disabledTools: [String] = []
    var allowedTools: [String] = []
    var workingDirectory = ""
    var messages: [ChatMessage] = []
    var tasks: [TaskItem] = []
    var contextStart = 0
    var contextSummary: String?
    var prunedIDs: [UUID] = []
    var createdAt = Date()
    var updatedAt = Date()
    /// Optional, so sessions saved before projects existed still load.
    var projectID: UUID?
}

@MainActor
@Observable
final class Session: Identifiable {
    let id: UUID
    var title: String
    var titleIsAuto: Bool
    var model: String
    var effort: Effort
    var permissionMode: PermissionMode
    var enabledGroups: Set<ToolGroup>
    var disabledTools: Set<String>
    /// Tools the user chose "Always allow" for in this session.
    var allowedTools: Set<String>
    var workingDirectory: URL
    var projectID: UUID?
    var createdAt: Date
    var updatedAt: Date

    /// Completed messages (full history, shown in the transcript).
    var messages: [ChatMessage]
    /// The assistant message being generated / whose tools are running. Kept apart from `messages`
    /// so streaming only invalidates one row.
    var live: ChatMessage?
    var tasks: [TaskItem]
    var subagents: [SubagentRun] = []
    var approvals: [PendingApproval] = []
    var state: SessionState = .idle
    var errorText: String?
    var statusText = ""

    // Context accounting
    /// Index in `messages` where the model's context currently starts (earlier turns are summarised).
    var contextStart: Int
    var contextSummary: String?
    /// Tool results whose content is trimmed when sent to the model.
    var prunedIDs: Set<UUID>
    var contextTokens = 0
    var contextLimit = 0
    var lastTokensPerSecond: Double = 0
    var liveTokens = 0
    var liveStartedAt: Date?
    /// When the request in progress was sent (the model may read for a long time before its first token).
    var liveRequestStartedAt: Date?
    /// Characters of tool-call arguments written so far in the request in progress.
    var liveToolChars = 0
    /// When the last piece of reasoning or text arrived. The MLX server sends a tool call only once it is
    /// complete, so a silence after this means the model is writing one (a file, a command).
    var liveLastDeltaAt: Date?

    // UI state
    var draft = ""
    var draftImages: [String] = []
    /// Files and folders attached to the next message.
    var draftAttachments: [URL] = []
    var showBrowser = false
    /// Tasks pane (every tool call and subagent of the session, with its output).
    var showInspector = false
    /// Environment pane (context, folder, connectors, models in memory).
    var showEnvironment = false
    var unread = false
    /// Files pane (the working folder, plus widgets the agent showed).
    var showArtifacts = false
    /// What the Files pane previews (see `ArtifactRef.id`: a file path or a widget id); nil = the folder tree.
    var artifactSelection: String?
    /// Folders expanded in the Files pane (absolute paths).
    var expandedFolders: Set<String> = []
    /// Tab of the right-hand workspace pane.
    var workspaceTab: WorkspaceTab = .files
    /// Step groups the user expanded in the transcript (by group id).
    var expandedSteps: Set<String> = []
    /// Rows the user expanded in the Tasks pane.
    var expandedTasks: Set<String> = []
    /// Playbooks in this session's system prompt (see Playbooks.pick).
    @ObservationIgnored var playbooks: [String] = []
    /// The to-do card above the composer is folded to its header.
    var todoCollapsed = false

    @ObservationIgnored var runTask: Task<Void, Never>?
    @ObservationIgnored private var browserStorage: BrowserController?
    @ObservationIgnored var onChange: ((Session) -> Void)?

    var browser: BrowserController {
        if let b = browserStorage { return b }
        let b = BrowserController()
        browserStorage = b
        return b
    }
    var hasBrowser: Bool { browserStorage != nil }

    var isBusy: Bool { state != .idle }

    init(data: SessionData) {
        id = data.id
        title = data.title
        titleIsAuto = data.titleIsAuto
        model = data.model
        effort = data.effort
        permissionMode = data.permissionMode
        enabledGroups = Set(data.enabledGroups)
        disabledTools = Set(data.disabledTools)
        allowedTools = Set(data.allowedTools)
        workingDirectory = URL(fileURLWithPath: data.workingDirectory.isEmpty ? NSHomeDirectory() : data.workingDirectory, isDirectory: true)
        projectID = data.projectID
        messages = data.messages
        tasks = data.tasks
        contextStart = min(data.contextStart, data.messages.count)
        contextSummary = data.contextSummary
        prunedIDs = Set(data.prunedIDs)
        createdAt = data.createdAt
        updatedAt = data.updatedAt
    }

    var data: SessionData {
        SessionData(id: id, title: title, titleIsAuto: titleIsAuto, model: model, effort: effort,
                    permissionMode: permissionMode, enabledGroups: Array(enabledGroups), disabledTools: Array(disabledTools),
                    allowedTools: Array(allowedTools), workingDirectory: workingDirectory.path, messages: messages,
                    tasks: tasks, contextStart: contextStart, contextSummary: contextSummary, prunedIDs: Array(prunedIDs),
                    createdAt: createdAt, updatedAt: updatedAt, projectID: projectID)
    }

    var project: Project? { ProjectStore.shared.project(id: projectID) }

    func move(to project: Project?) {
        projectID = project?.id
        touch()
    }

    func touch() {
        updatedAt = Date()
        onChange?(self)
    }

    /// Tool calls currently executing (for the activity monitor).
    var runningCalls: [ToolCall] { live?.toolCalls.filter { $0.status == .running || $0.status == .awaitingApproval } ?? [] }
}
