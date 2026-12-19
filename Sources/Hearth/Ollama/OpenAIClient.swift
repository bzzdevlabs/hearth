import Foundation

/// Chat backend for OpenAI-compatible local servers. Two of them can sit next to Ollama:
/// Hearth's built-in MLX server (models named "mlx://<id>", see OMLXServer) and one other server
/// set in Settings (LM Studio, llama.cpp server...; models named "openai://<id>").
final class OpenAIClient {
    static let shared = OpenAIClient()
    static let prefix = "openai://"

    /// Set from Settings. Empty base URL = no such server.
    nonisolated(unsafe) static var baseURL = ""
    nonisolated(unsafe) static var apiKey = ""

    /// True for every model that is not served by Ollama.
    static func isRemote(_ model: String) -> Bool { model.hasPrefix(prefix) || OMLXServer.isMLX(model) || MistralClient.isMistral(model) }
    /// The name without Hearth's server prefix.
    static func modelID(_ model: String) -> String {
        if model.hasPrefix(prefix) { return String(model.dropFirst(prefix.count)) }
        if OMLXServer.isMLX(model) { return String(model.dropFirst(OMLXServer.prefix.count)) }
        if MistralClient.isMistral(model) { return MistralClient.modelID(model) }
        return model
    }

    /// Server address and key for a model.
    private static func endpoint(for model: String?) -> (base: String, key: String) {
        if let model, OMLXServer.isMLX(model) { return (OMLXServer.baseURL, OMLXServer.apiKey) }
        return (baseURL, apiKey)
    }

    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 900
        cfg.timeoutIntervalForResource = 60 * 60 * 12
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    private func request(_ path: String, model: String? = nil, body: Any? = nil, timeout: TimeInterval? = nil) -> URLRequest? {
        let target = Self.endpoint(for: model)
        var base = target.base.trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        if base.hasSuffix("/v1") { base.removeLast(3) }
        guard !base.isEmpty, let url = URL(string: base + "/v1/" + path) else { return nil }
        var r = URLRequest(url: url)
        if let timeout { r.timeoutInterval = timeout }
        if !target.key.isEmpty { r.setValue("Bearer \(target.key)", forHTTPHeaderField: "Authorization") }
        if let body {
            r.httpMethod = "POST"
            // Sorted keys: a Swift dictionary lists its keys in a different order each time it is built, and the
            // server renders the tool list into the prompt in the order it receives. Without a stable order no two
            // requests share a prompt prefix, so the server's prompt cache never hits and every turn re-reads everything.
            r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    /// Model ids the server offers.
    func models() async throws -> [String] {
        guard let req = request("models", timeout: 4) else { return [] }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw OllamaError(message: "The OpenAI-compatible server returned HTTP \(http.statusCode)")
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return ((obj["data"] as? [[String: Any]]) ?? []).compactMap { $0["id"] as? String }.sorted()
    }

    /// Streamed chat completion (server-sent events). Tool-call fragments are assembled and delivered with the final chunk.
    func chat(_ r: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        var body: [String: Any] = [
            "model": Self.modelID(r.model),
            "stream": true,
            "stream_options": ["include_usage": true],
            "messages": Self.wireMessages(r.messages, reasoning: OMLXServer.isMLX(r.model) && ProcessInfo.processInfo.environment["HEARTH_REASONING_BACK"] == "1"),
        ]
        if !r.tools.isEmpty {
            body["tools"] = r.tools.map { t in
                ["type": "function",
                 "function": ["name": t.name, "description": t.summary, "parameters": t.parameters.any]] as [String: Any]
            }
        }
        if let t = r.temperature { body["temperature"] = t }
        if let n = r.numPredict { body["max_tokens"] = n }
        if case .string(let level)? = r.think { body["reasoning_effort"] = level }
        if case .bool(false)? = r.think { body["reasoning_effort"] = "none" }
        // The MLX server can end the reasoning after a number of tokens. For models that ignore the effort
        // level (Inkling 2 reasons as long at "none" as at "high") this is the only control that works.
        if let budget = r.thinkingBudget, budget > 0, OMLXServer.isMLX(r.model) { body["thinking_budget"] = budget }
        // The MLX server only enforces a JSON schema when built with its grammar extra; without it the
        // request is refused, so the schema is left to the prompt there. With it, a small helper model
        // answers in valid JSON every time and stops instead of rambling (measured on page digests).
        if let f = r.format, case .object = f, !OMLXServer.isMLX(r.model) || OMLXServer.enforcesSchemas {
            body["response_format"] = ["type": "json_schema", "json_schema": ["name": "answer", "schema": f.any]] as [String: Any]
        }

        let req = request("chat/completions", model: r.model, body: body)
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard let req else { throw OllamaError(message: "No OpenAI-compatible server is set in Settings.") }
                    let started = Date()
                    var firstToken: Date?
                    var calls: [Int: (id: String, name: String, args: String)] = [:]
                    var usage: [String: Any] = [:]
                    var finish: String?
                    let (bytes, resp) = try await session.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 200
                    var errorBody = ""
                    for try await line in bytes.lines {
                        if status >= 400 { errorBody += line; continue }
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" { break }
                        guard let data = payload.data(using: .utf8),
                              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                        if let err = obj["error"] {
                            throw OllamaError(message: Self.explain(((err as? [String: Any])?["message"] as? String) ?? "\(err)"))
                        }
                        if let u = obj["usage"] as? [String: Any] { usage = u }
                        var chunk = ChatChunk()
                        for choice in (obj["choices"] as? [[String: Any]]) ?? [] {
                            let delta = choice["delta"] as? [String: Any] ?? [:]
                            chunk.content += delta["content"] as? String ?? ""
                            chunk.thinking += (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String) ?? ""
                            for tc in (delta["tool_calls"] as? [[String: Any]]) ?? [] {
                                let index = (tc["index"] as? NSNumber)?.intValue ?? 0
                                var slot = calls[index] ?? (id: "", name: "", args: "")
                                if let id = tc["id"] as? String, !id.isEmpty { slot.id = id }
                                let f = tc["function"] as? [String: Any] ?? [:]
                                slot.name += f["name"] as? String ?? ""
                                slot.args += f["arguments"] as? String ?? ""
                                calls[index] = slot
                                chunk.toolName = slot.name
                                chunk.toolChars = calls.values.reduce(0) { $0 + $1.args.count }
                                if let r = slot.args.range(of: #""(?:path|file_path)"\s*:\s*"([^"]+)""#, options: .regularExpression) {
                                    chunk.toolPath = String(slot.args[r]).components(separatedBy: "\"").dropLast().last
                                }
                            }
                            if let reason = choice["finish_reason"] as? String { finish = reason }
                        }
                        if firstToken == nil, !chunk.content.isEmpty || !chunk.thinking.isEmpty || !calls.isEmpty { firstToken = Date() }
                        if !chunk.content.isEmpty || !chunk.thinking.isEmpty || chunk.toolName != nil { continuation.yield(chunk) }
                    }
                    if status == 401 || status == 403, OMLXServer.isMLX(r.model) {
                        // Hearth gives its own server its own key, so a refusal means the server on that port
                        // is someone else's: another account on this Mac has Hearth open.
                        throw OllamaError(message: OMLXServer.heldByAnotherAccount)
                    }
                    if status >= 400 {
                        let obj = (try? JSONSerialization.jsonObject(with: Data(errorBody.utf8))) as? [String: Any]
                        let message = ((obj?["error"] as? [String: Any])?["message"] as? String) ?? (obj?["detail"] as? String)
                        throw OllamaError(message: message.map(Self.explain) ?? "The OpenAI-compatible server returned HTTP \(status)")
                    }
                    if finish == nil && usage.isEmpty && !Task.isCancelled {
                        throw OllamaError(message: "The model stream ended unexpectedly.")
                    }
                    var last = ChatChunk()
                    last.done = true
                    last.doneReason = finish == "tool_calls" ? "stop" : finish
                    for index in calls.keys.sorted() {
                        let c = calls[index]!
                        var args = JSONValue.parse(c.args) ?? (c.args.trimmingCharacters(in: .whitespaces).isEmpty ? .object([:]) : .string(c.args))
                        if case .null = args { args = .object([:]) }
                        last.toolCalls.append(ToolCall(id: c.id.isEmpty ? "call_\(UUID().uuidString.prefix(8).lowercased())" : c.id,
                                                       name: c.name, arguments: args))
                    }
                    let now = Date()
                    last.stats = GenStats(
                        promptTokens: (usage["prompt_tokens"] as? NSNumber)?.intValue ?? 0,
                        outputTokens: (usage["completion_tokens"] as? NSNumber)?.intValue ?? 0,
                        evalSeconds: now.timeIntervalSince(firstToken ?? now),
                        totalSeconds: now.timeIntervalSince(started))
                    continuation.yield(last)
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Server errors a user can act on, said in Hearth's terms.
    static func explain(_ message: String) -> String {
        if message.contains("trust_remote_code") || message.contains("custom code which must be executed") {
            return "This model ships its own tokenizer code and has not been allowed to run it. Open Models and choose “Allow its code…” next to it, then send the message again."
        }
        if message.contains("memory guard") {
            return "The MLX server refused the request because too little memory is free for this model right now. Close a large app (a virtual machine, a browser), or set “Memory left to other apps” to Minimal in Settings.\n\n" + message
        }
        return message
    }

    static func wireMessages(_ messages: [ChatMessage], reasoning: Bool = false) -> [[String: Any]] {
        messages.map { m in
            switch m.role {
            case .assistant:
                var d: [String: Any] = ["role": "assistant", "content": m.content]
                // Qwen4's chat format can keep earlier reasoning when it comes back in this field. Off unless
                // HEARTH_REASONING_BACK=1: on the mini tasks it made the model reason several times more per turn
                // (10-14k output tokens a task against 3-5k) for the same score, so it is not the default.
                if reasoning, !m.thinking.isEmpty { d["reasoning_content"] = m.thinking }
                if !m.toolCalls.isEmpty {
                    d["tool_calls"] = m.toolCalls.map { tc in
                        ["id": tc.id, "type": "function",
                         "function": ["name": tc.name, "arguments": tc.arguments.jsonString()]] as [String: Any]
                    }
                }
                return d
            case .tool:
                return ["role": "tool", "tool_call_id": m.toolCallID ?? "", "content": m.content]
            case .user, .system:
                if m.images.isEmpty { return ["role": m.role.rawValue, "content": m.content] }
                var parts: [[String: Any]] = m.content.isEmpty ? [] : [["type": "text", "text": m.content]]
                for b64 in m.images {
                    parts.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]])
                }
                return ["role": m.role.rawValue, "content": parts]
            }
        }
    }
}
