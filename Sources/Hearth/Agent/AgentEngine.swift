import Foundation

/// Stateless helpers shared by the main loop and subagents.
enum Engine {
    struct Completion {
        var content = ""
        var thinking = ""
        var calls: [ToolCall] = []
        var stats: GenStats?
        var doneReason: String?
    }

    /// Stream one completion. `onDelta` is called at most ~25 times a second with the text received
    /// since the previous call and the number of chunks (≈ tokens) it covers.
    @MainActor
    /// A turn that only reasons for this many characters (about 7,000 tokens, two to three minutes on a laptop) is
    /// cut: some models, Qwen4 at higher effort among them, can reason without end and never act.
    static let thinkingLimit = Int(ProcessInfo.processInfo.environment["HEARTH_THINKING_LIMIT"] ?? "") ?? 48_000

    /// Tokens of reasoning allowed per request at each effort level, enforced by the MLX server: when they are
    /// spent the model has to act. Measured with Inkling 2 Mini on an M1 Pro (22 tokens a second): without a
    /// budget it planned for six minutes and more before writing anything, whatever the level.
    static func thinkingBudget(_ effort: Effort) -> Int {
        if let forced = Int(ProcessInfo.processInfo.environment["HEARTH_THINKING_BUDGET"] ?? "") { return forced }
        switch effort {
        case .off: return 64
        case .low: return 500
        case .medium: return 2_000
        case .high: return 8_000
        }
    }

    static func stream(_ req: ChatRequest, thinkingLimit: Int? = nil, onStatus: ((String) -> Void)? = nil,
                       onTool: ((_ name: String, _ chars: Int, _ path: String?) -> Void)? = nil,
                       onDelta: (_ content: String, _ thinking: String, _ tokens: Int) -> Void) async throws -> Completion {
        var out = Completion()
        var pendingContent = "", pendingThinking = ""
        var pendingTokens = 0
        var pendingChars = 0.0
        var lastFlush = Date.distantPast
        var tool: (name: String, chars: Int, path: String?)?
        var toolChanged = false
        for try await chunk in OllamaClient.shared.chat(req) {
            try Task.checkCancellation()
            if let status = chunk.status { onStatus?(status); continue }
            out.content += chunk.content
            out.thinking += chunk.thinking
            out.calls += chunk.toolCalls
            pendingContent += chunk.content
            pendingThinking += chunk.thinking
            // The server packs several tokens into one piece, so pieces are not tokens: estimate from the
            // text received (about 3.7 characters per token for English and code).
            pendingChars += Double(chunk.content.count + chunk.thinking.count)
            let estimate = Int(pendingChars / 3.7)
            if estimate > 0 { pendingTokens += estimate; pendingChars -= Double(estimate) * 3.7 }
            if let name = chunk.toolName { tool = (name, chunk.toolChars, chunk.toolPath ?? tool?.path); toolChanged = true }
            if chunk.done {
                out.stats = chunk.stats
                out.doneReason = chunk.doneReason
            }
            if let limit = thinkingLimit, !chunk.done, out.content.isEmpty, out.calls.isEmpty, tool == nil, out.thinking.count > limit {
                // Leaving the loop ends the stream, which cancels the request on the server.
                if !pendingThinking.isEmpty { onDelta("", pendingThinking, pendingTokens) }
                out.doneReason = "thinking_limit"
                return out
            }
            let now = Date()
            if chunk.done || now.timeIntervalSince(lastFlush) > 0.04 {
                if !pendingContent.isEmpty || !pendingThinking.isEmpty || pendingTokens > 0 {
                    onDelta(pendingContent, pendingThinking, pendingTokens)
                    pendingContent = ""
                    pendingThinking = ""
                    pendingTokens = 0
                }
                if toolChanged, let tool {
                    onTool?(tool.name, tool.chars, tool.path)
                    toolChanged = false
                }
                lastFlush = now
            }
        }
        return out
    }

    /// Map the requested effort onto what the model's `think` parameter accepts.
    static func thinkValue(_ effort: Effort, _ details: ModelDetails?) -> JSONValue? {
        guard let d = details, d.supportsThinking, !d.thinkingValues.isEmpty else { return nil }
        let levels = d.thinkingValues.compactMap { v -> String? in if case .string(let s) = v { return s }; return nil }
        let canDisable = d.thinkingValues.contains(.bool(false))
        switch effort {
        case .off:
            if canDisable { return .bool(false) }
            return levels.first.map { .string($0) } ?? .bool(false)
        case .low, .medium, .high:
            if levels.contains(effort.rawValue) { return .string(effort.rawValue) }
            if !levels.isEmpty {
                // Closest available level.
                let order = ["minimal", "low", "medium", "high", "max"]
                let want = order.firstIndex(of: effort.rawValue) ?? 1
                let best = levels.min { a, b in
                    abs((order.firstIndex(of: a) ?? 2) - want) < abs((order.firstIndex(of: b) ?? 2) - want)
                }
                return best.map { .string($0) }
            }
            return .bool(true)
        }
    }

    /// Stored form of an attachment: absolute path, folders with a trailing slash.
    static func attachmentPath(_ url: URL) -> String {
        var isDir: ObjCBool = false
        let path = url.standardizedFileURL.path
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        return isDir.boolValue && !path.hasSuffix("/") ? path + "/" : path
    }

    /// What the model is told about the files and folders attached to a user message.
    static func attachmentNote(_ paths: [String]?) -> String? {
        guard let paths, !paths.isEmpty else { return nil }
        let fm = FileManager.default
        let lines = paths.map { p -> String in
            if p.hasSuffix("/") {
                let n = (try? fm.contentsOfDirectory(atPath: p))?.count
                return "- \(p) (folder" + (n.map { ", \($0) items" } ?? "") + ")"
            }
            let size = (try? fm.attributesOfItem(atPath: p)[.size] as? Int64) ?? nil
            return "- \(p) (file" + (size.map { ", " + ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "") + ")"
        }
        return "[The user attached these to the message. Read them with your file tools when the task needs them.]\n" + lines.joined(separator: "\n")
    }

    static func estimateTokens(_ messages: [ChatMessage]) -> Int {
        var chars = 0
        var images = 0
        for m in messages {
            chars += m.content.count + m.thinking.count
            for c in m.toolCalls { chars += c.name.count + c.arguments.jsonString().count }
            images += m.images.count
        }
        return chars * 10 / 35 + images * 600
    }

    /// The project's instructions, then the memory and plugin skill sections, go last: everything before them is identical in every
    /// project and session, so the model server's cache of the prompt's start is reused.
    static func systemPrompt(tools: [AgentTool], workingDirectory: URL, isSubagent: Bool, offline: Bool = false, project: Project? = nil, memory: String = "", skills: String = "") -> String {
        var p = baseSystemPrompt(tools: tools, workingDirectory: workingDirectory, isSubagent: isSubagent, offline: offline)
        if let project, !project.instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            p += "\n\n# Project: \(project.name)\n" + project.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return p + memory + skills
    }

    private static func baseSystemPrompt(tools: [AgentTool], workingDirectory: URL, isSubagent: Bool, offline: Bool) -> String {
        let names = Set(tools.map(\.name))
        var p = isSubagent
            ? "You are a subagent of Hearth, an AI agent running locally on the user's Mac. You were given one self-contained task. Complete it with the tools you have, then reply with a final report: the findings or result, concrete and complete, because the report is all the main agent will see. Do not ask questions; make reasonable assumptions and state them.\n"
            : "You are Hearth, an AI agent running locally on the user's Mac. You help the user by thinking and by using tools on their machine.\n"
        guard !tools.isEmpty else {
            return p + "\nNo tools are available in this session, so answer from your own knowledge and say when you are unsure. Format replies in Markdown.\n\nDate: \(today())"
        }
        p += """

        # How to work
        - When a request needs information or action, use tools instead of guessing. Never invent file contents, command output, search results or URLs.
        - Work step by step: call a tool, read the result, decide the next step. Keep going until the task is done, then give a short final answer that says what you did and what you found.
        - If a tool returns an error, read it, fix the arguments or try another way. Do not repeat the same failing call.
        - A simple question that needs no tools gets a direct answer.
        """
        if names.contains("edit_file") {
            p += "\n- Change an existing file with edit_file, sending only the lines that change; create a file with write_file. Never write or rewrite a file through run_command (cat with a heredoc, sed, a script): it costs many times more output and the result cannot be checked."
        }
        if names.contains(InternalTools.updateTasks) {
            p += "\n- For work with 3 or more steps, first call update_tasks with your plan, then keep it current: one task in_progress, mark each completed when done."
        }
        if names.contains(InternalTools.showWidget) {
            p += "\n- When a chart, table, diagram or small interactive view explains something better than text, call show_widget."
        }
        if names.contains(InternalTools.delegate) {
            p += "\n- For a large independent subtask (broad research, reading many files), call delegate with complete instructions; do small things yourself."
        }
        if names.contains("browser_navigate") {
            p += "\n- The browser tools drive a real browser the user can see. After browser_navigate you get the page text with numbered elements; use those numbers with browser_click and browser_type."
        }
        if names.contains("web_search") {
            p += "\n- For facts that may have changed or that you do not know, use web_search, then web_fetch on the best result."
        }
        p += "\n- Format replies in Markdown. Be concise.\n\n# Environment\n"
        p += "Working directory: \(workingDirectory.path) (relative paths resolve here)\nSystem: macOS with zsh. Command-line tools are the BSD versions (for example `stat -f%z file`, `sed -i '' …`, `date -v+1d`), not GNU.\nDate: \(today())"
        if offline {
            p += "\nNetwork: none. This Mac works offline: do not download packages, clone repositories or fetch URLs, and do not suggest that the user does; use the toolchains and libraries already installed, and say so when something needed is missing."
        }
        p += Playbooks.promptSection(canRead: names.contains("read_playbook"))
        return p
    }

    /// Source files under a folder changed since a moment (build output and dependency folders are skipped).
    static func filesModified(since: Date, in dir: URL) -> [String] {
        let skip: Set<String> = [".git", "node_modules", "target", "build", ".build", "dist", "__pycache__", ".venv", "vendor", "DerivedData"]
        let fm = FileManager.default
        guard let walker = fm.enumerator(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        var seen = 0
        for case let url as URL in walker {
            seen += 1
            if seen > 4000 || out.count >= 50 { break }
            let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            if v?.isDirectory == true {
                if skip.contains(url.lastPathComponent) || walker.level > 5 { walker.skipDescendants() }
                continue
            }
            if let m = v?.contentModificationDate, m >= since.addingTimeInterval(-1) { out.append(url.standardizedFileURL.path) }
        }
        return out
    }

    /// A title made from the first words of a request, without a model.
    static func quickTitle(from text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \t#*`>-_\"'“”")) }.first { !$0.isEmpty } ?? ""
        let words = line.split(separator: " ")
        var title = words.prefix(7).joined(separator: " ")
        if words.count > 7 { title += "…" }
        title = title.trimmingCharacters(in: CharacterSet(charactersIn: " .,:;"))
        if let first = title.first { title = first.uppercased() + title.dropFirst() }
        return String(title.prefix(60))
    }

    static func today() -> String {
        let f = DateFormatter()
        f.dateFormat = "EEEE d MMMM yyyy"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let u = error as? URLError, u.code == .cancelled { return true }
        return false
    }
}

// MARK: - Main loop

@MainActor
extension Session {
    func send(_ text: String, images: [String] = [], attachments: [URL] = []) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isBusy, !(trimmed.isEmpty && images.isEmpty && attachments.isEmpty), !model.isEmpty else { return }
        if MistralClient.isMistral(model) {
            // Nothing goes to Mistral while offline; the first message to it says once, in the transcript, what is sent.
            if AppSettings.shared.v.offline { errorText = MistralClient.offlineRefusal; return }
            if !MistralKey.isSet { errorText = MistralClient.noKey; return }
            if !messages.contains(where: { $0.role == .assistant && $0.content == MistralClient.privacyNote }) {
                messages.append(ChatMessage(role: .assistant, content: MistralClient.privacyNote))
            }
        }
        errorText = nil
        let first = !messages.contains { $0.role == .user }
        let paths = attachments.map(Engine.attachmentPath)
        messages.append(ChatMessage(role: .user, content: trimmed, images: images, attachments: paths.isEmpty ? nil : paths))
        if first && titleIsAuto {
            generateTitle(from: trimmed.isEmpty ? paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") : trimmed)
        }
        state = .running
        touch()
        runTask = Task { [weak self] in await self?.run() }
    }

    func stop() {
        runTask?.cancel()
        let waiting = approvals
        approvals = []
        for a in waiting { a.resume(.deny) }
    }

    func resolve(_ approval: PendingApproval, _ decision: ApprovalDecision) {
        guard let i = approvals.firstIndex(where: { $0.id == approval.id }) else { return }
        approvals.remove(at: i)
        if case .allowAlways = decision { allowedTools.insert(approval.toolName) }
        if approvals.isEmpty, state == .waitingApproval { state = .running }
        approval.resume(decision)
    }

    private func run() async {
        let settings = AppSettings.shared
        PluginStore.shared.reload()  // plugins may have been installed or switched from the command line meanwhile
        let details = await ModelStore.shared.details(for: model)
        let numCtx = settings.numCtx(for: model, details: details)
        contextLimit = numCtx
        if details?.supportsTools ?? true, PluginStore.shared.enabledMCPServers.contains(where: { $0.kind == .stdio }) {
            statusText = "Starting MCP servers…"
            await MCPManager.shared.prepare(sessionID: id)
        }
        let tools = (details?.supportsTools ?? true) ? ToolRegistry.tools(for: self) : []
        let think = Engine.thinkValue(effort, details)
        let vision = details?.supportsVision ?? false
        // Playbooks that fit this folder and this request go with the request itself (not in the system prompt,
        // which stays the same for every session so the server's cache of it is reused). Each is given once.
        if let i = messages.lastIndex(where: { $0.role == .user && !$0.hidden }), messages[i].appNote == nil {
            // A plugin command is shown as typed; its text goes with the request, ahead of any playbooks that fit it.
            let command = PluginStore.shared.expandCommand(messages[i].content)
            let fresh = Playbooks.pick(prompt: command ?? messages[i].content, workingDirectory: workingDirectory).filter { !playbooks.contains($0) }
            let playbookNote = Playbooks.note(for: fresh)
            if command != nil || playbookNote != nil {
                messages[i].appNote = [command, playbookNote].compactMap { $0 }.joined(separator: "\n\n")
                if playbookNote != nil { playbooks += fresh }
            }
        }
        let toolNames = Set(tools.map(\.name))
        let skills = toolNames.contains(PluginTools.readSkill) ? PluginStore.shared.skillPromptSection() : ""
        let memory = MemoryStore.shared.promptSection(projectID: projectID, canSave: toolNames.contains(MemoryTools.remember), canRecall: toolNames.contains(MemoryTools.recall))
        let system = Engine.systemPrompt(tools: tools, workingDirectory: workingDirectory, isSubagent: false, offline: settings.v.offline, project: project, memory: memory, skills: skills)
        if OMLXServer.isMLX(model) { await OMLXServer.shared.makeRoom(for: OpenAIClient.modelID(model)) }
        var steps = 0
        var nudged = false
        var repeats: [String: Int] = [:]
        var probing = 0
        var probingNotes = 0
        var thinkingCuts = 0
        var changed: Set<String> = []
        var checks = 0
        var checkAsked = false

        do {
            while true {
                try Task.checkCancellation()
                steps += 1
                let maxSteps = Automation.stepOverride ?? settings.v.maxSteps
                if steps > maxSteps {
                    messages.append(ChatMessage(role: .assistant, content: "_Stopped after \(maxSteps) steps. Send “continue” to keep going._"))
                    break
                }
                await compactIfNeeded(numCtx: numCtx, system: system)
                statusText = MistralClient.isMistral(model) ? "Sending to Mistral…" : steps == 1 && ModelStore.shared.running.contains(where: { $0.name == model }) == false ? "Loading \(model)…" : "Reading the conversation…"
                liveRequestStartedAt = Date()
                liveToolChars = 0
                liveLastDeltaAt = nil
                live = ChatMessage(role: .assistant)
                liveTokens = 0
                liveStartedAt = nil

                var req = ChatRequest(model: model, messages: wireContext(system: system, vision: vision), tools: tools, think: think, numCtx: numCtx)
                req.temperature = tools.isEmpty ? nil : 0.6
                req.thinkingBudget = Engine.thinkingBudget(effort)
                let done = try await Engine.stream(req, thinkingLimit: tools.isEmpty ? nil : Engine.thinkingLimit, onStatus: { [weak self] status in
                    self?.statusText = status
                }, onTool: { [weak self] name, chars, path in
                    guard let self else { return }
                    // The model is writing a tool call: say which, so a long file does not look like a stall.
                    let file = path.map { ($0 as NSString).lastPathComponent }
                    switch name {
                    case "write_file": self.statusText = "Writing \(file ?? "a file")…"
                    case "edit_file": self.statusText = "Editing \(file ?? "a file")…"
                    case "run_command": self.statusText = "Preparing a command…"
                    case "": self.statusText = "Preparing a step…"
                    default: self.statusText = "Preparing \(name.replacingOccurrences(of: "_", with: " "))…"
                    }
                    self.liveToolChars = chars
                }) { [weak self] content, thinking, tokens in
                    guard let self else { return }
                    if self.liveStartedAt == nil { self.liveStartedAt = Date() }
                    self.liveTokens += tokens
                    self.liveLastDeltaAt = Date()
                    if !thinking.isEmpty { self.live?.thinking += thinking; self.statusText = "Reasoning…" }
                    if !content.isEmpty { self.live?.content += content; self.statusText = "Writing…" }
                }

                var msg = live ?? ChatMessage(role: .assistant)
                msg.content = done.content
                msg.thinking = done.thinking
                msg.stats = done.stats
                if let s = done.stats {
                    contextTokens = s.promptTokens + s.outputTokens
                    if s.tokensPerSecond > 0 { lastTokensPerSecond = s.tokensPerSecond }
                }
                msg.toolCalls = done.calls.map { call in
                    var c = call
                    let tool = tools.first { $0.name == c.name } ?? ToolRegistry.find(c.name)
                    c.preview = tool?.preview(c.arguments) ?? c.name
                    c.label = tool?.label(c.arguments)
                    return c
                }
                if done.doneReason == "thinking_limit" {
                    // A turn that only reasons, past the limit. It may be a loop (seen with Qwen4) or a long plan
                    // (seen with Inkling drafting a whole parser in its head). Either way the reasoning is kept:
                    // it goes back to the model as its own notes, so nothing has to be thought again, and it is
                    // asked to act on them.
                    thinkingCuts += 1
                    let notes = msg.thinking
                    msg.thinking = String(notes.prefix(1500)) + "\n… [reasoning stopped by the app after \(Engine.thinkingLimit / 1000)k characters; it continues as notes below]"
                    msg.content = "My working notes so far:\n\n" + notes
                    live = nil
                    messages.append(msg)
                    if thinkingCuts >= 3 {
                        messages.append(ChatMessage(role: .assistant, content: "_Stopped: the model kept reasoning without acting. Try a lower reasoning effort, or split the task._"))
                        break
                    }
                    messages.append(ChatMessage(role: .user, content: "Note from the app: that was a long stretch of reasoning without any action, so I stopped it and kept it above as your notes. Do not plan again. Act now: if this is code, write the file as a skeleton that compiles (types, signatures, empty bodies), then fill it in one function at a time, settling each detail when you reach it; otherwise make the next tool call or give your answer.", hidden: true))
                    continue
                }
                if done.doneReason == "length", msg.toolCalls.isEmpty {
                    msg.content += "\n\n_(Output limit reached.)_"
                }
                live = msg

                if msg.toolCalls.isEmpty {
                    if msg.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !nudged {
                        // Reasoning-only turn: some models think and then stop. Nudge once.
                        nudged = true
                        live = nil
                        messages.append(ChatMessage(role: .user, content: "You stopped without answering. Give your answer to the user now, or call a tool.", hidden: true))
                        continue
                    }
                    // The model says it is done. If it changed files and the folder has a build or tests, check
                    // before believing it: run them (autonomous mode) or ask the model to (other modes), and hand
                    // back the failure. At most two rounds, so a check that cannot pass does not trap the run.
                    if settings.v.verifyBeforeFinish, !changed.isEmpty, checks < 2, tools.contains(where: { $0.name == "run_command" }),
                       let check = ProjectCheck.command(in: workingDirectory, changed: Array(changed)) {
                        if permissionMode == .auto, let runner = ToolRegistry.find("run_command") {
                            checks += 1
                            statusText = "Checking the work…"
                            let ctx = ToolContext(sessionID: id, workingDirectory: workingDirectory, browser: { [unowned self] in self.browser })
                            let out = try? await runner.run(["command": .string(check), "timeout_seconds": 300], ctx)
                            if let out, out.isError, !Task.isCancelled {
                                messages.append(msg)
                                live = nil
                                changed.removeAll()
                                messages.append(ChatMessage(role: .user, content: "Note from the app: before accepting your answer I ran the project's check, `\(check)`, and it did not pass.\n\n\(out.text.clipped(6000))\n\nFind the cause and fix it, then give your answer again.", hidden: true))
                                continue
                            }
                            if out != nil { msg.content += "\n\n_Checked by Hearth: `\(check.components(separatedBy: " 2>&1").first ?? check)` passes._" }
                        } else if !checkAsked {
                            checkAsked = true
                            messages.append(msg)
                            live = nil
                            messages.append(ChatMessage(role: .user, content: "Note from the app: before you finish, run `\(check)` and fix whatever fails. If you already ran exactly this after your last change and it passed, say so and finish.", hidden: true))
                            continue
                        }
                    }
                    messages.append(msg)
                    live = nil
                    break
                }

                // Guard against a model looping on the identical call.
                for (i, c) in msg.toolCalls.enumerated() {
                    let sig = c.name + c.arguments.jsonString()
                    repeats[sig, default: 0] += 1
                    if repeats[sig]! > 3 {
                        live?.toolCalls[i].status = .failed
                        live?.toolCalls[i].result = "You have already made this exact call \(repeats[sig]! - 1) times. Use the earlier result, or try a different approach."
                    }
                }

                let turnStart = Date()
                let toolMessages = await executeCalls(tools: tools, vision: vision)
                let called = Set((live?.toolCalls ?? []).map(\.name))
                for c in live?.toolCalls ?? [] where c.status == .done && (c.name == "write_file" || c.name == "edit_file") {
                    if let p = c.arguments.string("path") ?? c.arguments.string("file_path") {
                        let full = (p as NSString).expandingTildeInPath
                        changed.insert(full.hasPrefix("/") ? full : workingDirectory.appendingPathComponent(full).standardizedFileURL.path)
                    }
                }
                if let finished = live { messages.append(finished) }
                messages.append(contentsOf: toolMessages)
                live = nil
                // Guard against probing without progress: small models can spend dozens of turns running one
                // experiment after another on a bug they have not reasoned about. After six turns of commands
                // with no file written, ask for the reasoning, at most twice in a run (a model that verifies
                // its finished work also runs commands in a row; the note costs it one turn).
                // A command can change files too (a formatter, a generator, a model that edits with sed).
                let byCommand = called.contains("run_command") ? Engine.filesModified(since: turnStart, in: workingDirectory) : []
                changed.formUnion(byCommand)
                if called.contains("write_file") || called.contains("edit_file") || !byCommand.isEmpty { probing = 0 }
                else if called.contains("run_command") { probing += 1 }
                if probing >= 6, probingNotes < 2 {
                    probing = 0
                    probingNotes += 1
                    messages.append(ChatMessage(role: .user, content: "Note from the app: you have run several commands in a row without changing a file. Stop probing. Think carefully about what the results so far prove, name the single most likely cause, and fix it in one edit. If you cannot name the cause, re-read the specification and the exact input first.", hidden: true))
                }
                touch()
            }
        } catch {
            if var partial = live {
                // Keep what was produced; unfinished tool calls are marked so the model is not confused later.
                for i in partial.toolCalls.indices where partial.toolCalls[i].status != .done && partial.toolCalls[i].status != .failed {
                    partial.toolCalls[i].status = .denied
                    partial.toolCalls[i].result = "Cancelled."
                }
                if !partial.content.isEmpty || !partial.toolCalls.isEmpty || !partial.thinking.isEmpty {
                    messages.append(partial)
                    for c in partial.toolCalls {
                        messages.append(ChatMessage(role: .tool, content: c.result ?? "Cancelled.", toolName: c.name, toolCallID: c.id))
                    }
                }
            }
            live = nil
            if !Engine.isCancellation(error) && !Task.isCancelled {
                errorText = Self.describe(error, model: model)
            }
        }
        for run in subagents where run.status == .running { run.status = .cancelled; run.finishedAt = Date() }
        statusText = ""
        state = .idle
        runTask = nil
        if SessionStore.shared.selectedID != id { unread = true }
        touch()
    }

    static func describe(_ error: Error, model: String) -> String {
        // The Mistral client words its own errors (key, access, rate limit, network); none of them is about Ollama.
        if MistralClient.isMistral(model) { return error.localizedDescription }
        if let u = error as? URLError, [.cannotConnectToHost, .networkConnectionLost, .timedOut, .cannotFindHost].contains(u.code) {
            return "Cannot reach the local Ollama server. Open Models to check its status."
        }
        let text = error.localizedDescription
        if text.contains("not found") { return "Model “\(model)” is not installed. Pick another model or download it in Models." }
        if text.contains("does not support tools") { return "“\(model)” does not support tools. Turn tools off for this session or pick another model." }
        return text
    }

    // MARK: Context

    /// Messages sent to the model: system prompt, optional summary of compacted turns, then the live window.
    func wireContext(system: String, vision: Bool) -> [ChatMessage] {
        var out = [ChatMessage(role: .system, content: system)]
        if let s = contextSummary, !s.isEmpty {
            out.append(ChatMessage(role: .user, content: "Summary of the earlier part of this conversation (older messages were compacted):\n\n\(s)"))
            out.append(ChatMessage(role: .assistant, content: "Understood. I will continue from there."))
        }
        let start = min(max(contextStart, 0), messages.count)
        for m in messages[start...] {
            var m = m
            if prunedIDs.contains(m.id) {
                m.content = String(m.content.prefix(160)) + "\n… [older tool result trimmed to save context]"
                m.images = []
            }
            if !vision { m.images = [] }
            if m.role == .user, let note = Engine.attachmentNote(m.attachments) {
                m.content = m.content.isEmpty ? note : m.content + "\n\n" + note
            }
            if m.role == .user, let note = m.appNote {
                m.content = m.content.isEmpty ? note : m.content + "\n\n" + note
            }
            out.append(m)
        }
        return out
    }

    /// Keep the prompt inside the context window: first trim old tool results, then summarise old turns.
    private func compactIfNeeded(numCtx: Int, system: String) async {
        let budget = Int(Double(numCtx) * 0.72)
        guard contextTokens > budget else { return }
        statusText = "Compacting context…"
        let start = min(contextStart, messages.count)

        // 1. Trim all but the three most recent large tool results.
        let candidates = messages[start...].filter { $0.role == .tool && $0.content.count > 400 && !prunedIDs.contains($0.id) }
        for m in candidates.dropLast(3) { prunedIDs.insert(m.id) }
        var estimate = Engine.estimateTokens(wireContext(system: system, vision: true))
        if estimate < Int(Double(numCtx) * 0.55) { contextTokens = estimate; return }

        // 2. Summarise everything before the latest user message.
        if let lastUser = messages.lastIndex(where: { $0.role == .user && !$0.hidden }), lastUser > start {
            var transcript = ""
            if let s = contextSummary { transcript += "Earlier summary:\n\(s)\n\n" }
            for m in messages[start..<lastUser] {
                switch m.role {
                case .user: transcript += "User: \(m.content)\n\n"
                case .assistant:
                    if !m.content.isEmpty { transcript += "Assistant: \(m.content)\n\n" }
                    for c in m.toolCalls { transcript += "Assistant called \(c.name) \(c.arguments.jsonString().prefix(300))\n" }
                case .tool: transcript += "Result of \(m.toolName ?? "tool"): \(m.content.prefix(600))\n\n"
                case .system: break
                }
            }
            let prompt = "Summarise the conversation below so work can continue without it. Keep: the user's goals and preferences, decisions made, facts and file paths discovered, what has been done, and what is still open. Be specific and compact (under 400 words). Write the summary only.\n\n---\n\(transcript.clipped(numCtx * 2))"
            var req = ChatRequest(model: model, messages: [ChatMessage(role: .user, content: prompt)], numCtx: numCtx)
            req.think = Engine.thinkValue(.off, await ModelStore.shared.details(for: model))
            req.numPredict = 900
            if let summary = try? await OllamaClient.shared.complete(req), !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                contextSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                contextStart = lastUser
            }
        } else {
            // One very long turn: keep only the latest tool result in full.
            let rest = messages[start...].filter { $0.role == .tool && $0.content.count > 400 && !prunedIDs.contains($0.id) }
            for m in rest.dropLast(1) { prunedIDs.insert(m.id) }
        }
        estimate = Engine.estimateTokens(wireContext(system: system, vision: true))
        contextTokens = estimate
    }

    // MARK: Titles

    private func generateTitle(from text: String) {
        let settings = AppSettings.shared
        let sessionModel = model
        Task { [weak self] in
            let store = ModelStore.shared
            let utility = settings.v.utilityModel
            guard !utility.isEmpty, store.isInstalled(utility) else {
                // No helper model: asking the session's own model would run next to its first turn on the same
                // GPU (twelve seconds on a laptop, and a reasoning model spends the 60 tokens thinking). The
                // first words of the request make a good enough title.
                guard let self, self.titleIsAuto else { return }
                let quick = Engine.quickTitle(from: text)
                if !quick.isEmpty { self.title = quick; self.touch() }
                return
            }
            let useModel = utility
            let details = await store.details(for: useModel)
            var req = ChatRequest(
                model: useModel,
                messages: [ChatMessage(role: .user, content: "Write a title of 2 to 6 words for a conversation that begins with the message below. Use the language of the message. No quotes, no final punctuation.\n\nMessage: \(text.prefix(800))")],
                // Same context size as normal use of that model, otherwise Ollama reloads it.
                numCtx: settings.numCtx(for: useModel, details: details))
            req.think = Engine.thinkValue(.off, details)
            req.numPredict = 60
            req.temperature = 0.3
            req.format = ["type": "object", "properties": ["title": ["type": "string"]], "required": ["title"]]
            guard let raw = try? await OllamaClient.shared.complete(req) else { return }
            var title = JSONValue.parse(raw)?.string("title") ?? raw
            title = title.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t\"'“”.#*"))
            if let line = title.split(separator: "\n").first { title = String(line) }
            let words = title.split(separator: " ")
            if words.count > 7 { title = words.prefix(7).joined(separator: " ") + "…" }
            if let first = title.first { title = first.uppercased() + title.dropFirst() }
            guard let self, !title.isEmpty, self.titleIsAuto else { return }
            self.title = String(title.prefix(60))
            self.touch()
        }
    }

    // MARK: Tool execution

    /// Runs the tool calls of `live` and returns the tool-result messages (in call order).
    private func executeCalls(tools: [AgentTool], vision: Bool) async -> [ChatMessage] {
        guard let calls = live?.toolCalls, !calls.isEmpty else { return [] }
        var outputs = [ToolOutput?](repeating: nil, count: calls.count)
        let update: (Int, ToolCall) -> Void = { [weak self] i, c in
            guard let self, self.live != nil, i < self.live!.toolCalls.count else { return }
            self.live!.toolCalls[i] = c
        }

        let parallel = calls.count > 1 && calls.allSatisfy { $0.name == InternalTools.delegate }
        if parallel {
            await withTaskGroup(of: (Int, ToolOutput).self) { group in
                for (i, c) in calls.enumerated() {
                    group.addTask { @MainActor [weak self] in
                        guard let self else { return (i, ToolOutput("Cancelled.", isError: true)) }
                        return (i, await self.perform(c, tools: tools, agentLabel: nil) { update(i, $0) })
                    }
                }
                for await (i, out) in group { outputs[i] = out }
            }
        } else {
            for (i, c) in calls.enumerated() {
                if Task.isCancelled {
                    var cancelled = live?.toolCalls[i] ?? c
                    cancelled.status = .denied
                    cancelled.result = "Cancelled."
                    update(i, cancelled)
                    outputs[i] = ToolOutput("Cancelled by the user.", isError: true)
                    continue
                }
                if let preset = live?.toolCalls[i], preset.status == .failed, let r = preset.result {
                    outputs[i] = ToolOutput(r, isError: true)   // repeat guard
                    continue
                }
                outputs[i] = await perform(c, tools: tools, agentLabel: nil) { update(i, $0) }
            }
        }

        var result: [ChatMessage] = []
        for (i, c) in calls.enumerated() {
            let out = outputs[i] ?? ToolOutput("No result.", isError: true)
            result.append(ChatMessage(role: .tool, content: out.text, toolName: c.name, toolCallID: c.id))
            if !out.images.isEmpty, vision {
                result.append(ChatMessage(role: .user, content: "[Image returned by \(c.name)]", images: out.images, hidden: true))
            }
        }
        return result
    }

    /// Permission check + execution of one call. `update` receives the call as its status changes.
    func perform(_ original: ToolCall, tools: [AgentTool], agentLabel: String?, update: (ToolCall) -> Void) async -> ToolOutput {
        var call = original
        func finish(_ out: ToolOutput, _ status: ToolCallStatus) -> ToolOutput {
            call.status = status
            call.result = out.text
            if let l = out.label, !l.isEmpty { call.label = l }
            call.widget = out.widget
            call.finishedAt = Date()
            update(call)
            return out
        }

        guard let tool = tools.first(where: { $0.name == call.name }) else {
            let known = tools.map(\.name).joined(separator: ", ")
            return finish(ToolOutput("Unknown tool “\(call.name)”. Available tools: \(known.isEmpty ? "none" : known).", isError: true), .failed)
        }
        if call.arguments.objectValue == nil {
            return finish(ToolOutput("Arguments for \(call.name) must be a JSON object matching its schema.", isError: true), .failed)
        }
        call.preview = tool.preview(call.arguments)
        call.label = tool.label(call.arguments)

        let ctx = ToolContext(sessionID: id, workingDirectory: workingDirectory, browser: { [unowned self] in
            if !self.showBrowser { self.setShown(.browser, true) }
            return self.browser
        }, helperModel: Digester.helperModel(sessionModel: model), projectID: projectID)
        let settings = AppSettings.shared
        let risk = tool.effectiveRisk(call.arguments, ctx)
        let decision = Permissions.decide(
            tool: tool.name, risk: risk,
            mode: settings.effectiveMode(permissionMode, model: model),
            rule: settings.rule(for: tool.name),
            sessionAllowed: allowedTools.contains(tool.name) && risk == tool.risk)

        switch decision {
        case .allow: break
        case .deny(let reason):
            return finish(ToolOutput(reason, isError: true), .denied)
        case .ask:
            call.status = .awaitingApproval
            update(call)
            let detail = call.arguments.jsonString(pretty: true)
            let answer: ApprovalDecision = await withCheckedContinuation { cont in
                approvals.append(PendingApproval(callID: call.id, toolName: tool.name, preview: call.preview ?? tool.name,
                                                 detail: detail, risk: risk, agentLabel: agentLabel) { cont.resume(returning: $0) })
                state = .waitingApproval
                if SessionStore.shared.selectedID != id { unread = true }
            }
            if case .deny = answer {
                return finish(ToolOutput("The user declined this action. Do not retry it; ask what they would like instead or continue without it.", isError: true), .denied)
            }
        }
        if Task.isCancelled { return finish(ToolOutput("Cancelled by the user.", isError: true), .denied) }

        call.status = .running
        call.startedAt = Date()
        update(call)
        statusText = call.label ?? call.preview ?? tool.name

        do {
            let out: ToolOutput
            switch tool.name {
            case InternalTools.updateTasks:
                let parsed = InternalTools.parseTasks(call.arguments)
                guard !parsed.isEmpty else { throw ToolError("tasks must be a non-empty array of {title, status}.") }
                tasks = parsed
                todoCollapsed = false
                let done = parsed.filter { $0.status == .completed }.count
                out = ToolOutput("Task list updated: \(done)/\(parsed.count) completed.")
            case InternalTools.showWidget:
                guard let html = call.arguments.string("html"), !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw ToolError("html is required.")
                }
                let w = WidgetPayload(title: call.arguments.string("title") ?? "Widget", html: html)
                out = ToolOutput("Widget “\(w.title)” is now shown to the user.", widget: w)
            case InternalTools.delegate:
                guard agentLabel == nil else { throw ToolError("Subagents cannot delegate further.") }
                guard let prompt = call.arguments.string("prompt"), !prompt.isEmpty else { throw ToolError("prompt is required.") }
                out = await runSubagent(label: call.arguments.string("description") ?? "Subtask", prompt: prompt, tools: tools)
            default:
                out = try await tool.run(call.arguments, ctx)
            }
            return finish(out, out.isError ? .failed : .done)
        } catch {
            if Engine.isCancellation(error) || Task.isCancelled {
                return finish(ToolOutput("Cancelled by the user.", isError: true), .denied)
            }
            return finish(ToolOutput("Error: \(error.localizedDescription)", isError: true), .failed)
        }
    }

    // MARK: Subagents

    private func runSubagent(label: String, prompt: String, tools: [AgentTool]) async -> ToolOutput {
        let settings = AppSettings.shared
        let store = ModelStore.shared
        let preferred = settings.v.subagentModel
        let subModel = (!preferred.isEmpty && store.isInstalled(preferred)) ? preferred : model
        let details = await store.details(for: subModel)
        let numCtx = settings.numCtx(for: subModel, details: details)
        let excluded = Set([InternalTools.delegate, InternalTools.updateTasks, InternalTools.showWidget]).union(MemoryTools.names).union(PluginTools.names)
        let subTools = (details?.supportsTools ?? true) ? tools.filter { !excluded.contains($0.name) } : []
        let vision = details?.supportsVision ?? false
        let think = Engine.thinkValue(effort == .high ? .medium : effort, details)

        let run = SubagentRun(label: label, prompt: prompt, model: subModel)
        subagents.append(run)
        if !showInspector { setShown(.tasks, true) }

        var msgs = [
            ChatMessage(role: .system, content: Engine.systemPrompt(tools: subTools, workingDirectory: workingDirectory, isSubagent: true, project: project)),
            ChatMessage(role: .user, content: prompt),
        ]
        var final = ""
        do {
            for step in 1...25 {
                try Task.checkCancellation()
                run.steps = step
                run.activity = "Thinking…"
                var req = ChatRequest(model: subModel, messages: msgs, tools: subTools, think: think, numCtx: numCtx)
                req.temperature = 0.6
                req.thinkingBudget = Engine.thinkingBudget(effort)
                let done = try await Engine.stream(req) { content, _, tokens in
                    run.tokens += tokens
                    if !content.isEmpty { run.activity = "Writing…" }
                }
                msgs.append(ChatMessage(role: .assistant, content: done.content, thinking: done.thinking, toolCalls: done.calls))
                if done.calls.isEmpty {
                    final = done.content
                    break
                }
                for c in done.calls {
                    run.toolCalls += 1
                    let out = await perform(c, tools: subTools, agentLabel: label) { run.activity = $0.label ?? $0.preview ?? $0.name }
                    msgs.append(ChatMessage(role: .tool, content: out.text, toolName: c.name, toolCallID: c.id))
                    if !out.images.isEmpty, vision {
                        msgs.append(ChatMessage(role: .user, content: "[Image returned by \(c.name)]", images: out.images))
                    }
                }
                // Simple context guard for the subagent: trim older tool results when the prompt grows large.
                if let s = done.stats, s.promptTokens + s.outputTokens > Int(Double(numCtx) * 0.7) {
                    let toolIdx = msgs.indices.filter { msgs[$0].role == .tool && msgs[$0].content.count > 400 }
                    for i in toolIdx.dropLast(2) {
                        msgs[i].content = String(msgs[i].content.prefix(160)) + "\n… [trimmed]"
                    }
                }
                if step == 25 { final = done.content.isEmpty ? "The subagent ran out of steps before finishing." : done.content }
            }
            run.status = .done
            run.activity = "Done"
        } catch {
            let cancelled = Engine.isCancellation(error) || Task.isCancelled
            run.status = cancelled ? .cancelled : .failed
            run.activity = cancelled ? "Cancelled" : "Failed"
            final = cancelled ? "The subagent was cancelled." : "The subagent failed: \(error.localizedDescription)"
            run.result = final
            run.finishedAt = Date()
            return ToolOutput(final, isError: true)
        }
        if final.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { final = "The subagent finished without a report." }
        run.result = final
        run.finishedAt = Date()
        return ToolOutput("Report from subagent “\(label)”:\n\n\(final.clipped(8000))")
    }
}
