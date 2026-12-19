import Foundation

// MARK: - Wire types

struct OllamaModel: Identifiable, Hashable {
    var name: String
    var size: Int64
    var family: String
    var parameterSize: String
    var quantization: String
    var contextLength: Int?
    var modifiedAt: Date?
    var id: String { name }
}

struct ModelDetails: Hashable {
    var capabilities: Set<String> = []
    var contextLength: Int?
    /// Values accepted by `think` (false/true and/or "low"/"medium"/"high"...). Empty = no thinking.
    var thinkingValues: [JSONValue] = []
    var parameterSize: String = ""
    var quantization: String = ""
    var family: String = ""

    var supportsTools: Bool { capabilities.contains("tools") }
    var supportsThinking: Bool { capabilities.contains("thinking") }
    var supportsVision: Bool { capabilities.contains("vision") }
}

struct RunningModel: Identifiable, Hashable {
    var name: String
    var size: Int64
    var sizeVRAM: Int64
    var contextLength: Int
    var expiresAt: Date?
    var id: String { name }
}

struct PullProgress {
    var status: String
    var digest: String?
    var total: Int64?
    var completed: Int64?
}

struct ChatChunk {
    var content = ""
    var thinking = ""
    var toolCalls: [ToolCall] = []
    /// While the model is still writing a tool call: its name, how many characters of arguments so far, and the
    /// file path among them once it is there. Lets the app show progress during a long write.
    var toolName: String?
    var toolChars = 0
    var toolPath: String?
    var done = false
    var doneReason: String?
    var stats: GenStats?
    /// A line for the session's status while nothing else arrives (a cloud API asking to wait).
    var status: String?
}

struct ChatRequest {
    var model: String
    var messages: [ChatMessage]
    var tools: [AgentTool] = []
    /// nil = model default; .bool / .string("low"|"medium"|"high") otherwise.
    var think: JSONValue?
    var numCtx: Int = 16384
    var temperature: Double?
    var numPredict: Int?
    /// Most tokens the model may spend reasoning in this request before it has to act (MLX server only).
    var thinkingBudget: Int?
    /// "json" or a JSON schema object for structured output.
    var format: JSONValue?
    var keepAlive: String = ChatRequest.defaultKeepAlive
    /// Set from Settings (how long a model stays loaded after its last use).
    nonisolated(unsafe) static var defaultKeepAlive = "10m"
    /// Ollama models that stay loaded for as long as Hearth runs (the helper model, see Settings).
    nonisolated(unsafe) static var pinned: Set<String> = []
}

struct OllamaError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

// MARK: - Client

/// Thin HTTP client for a local Ollama server (native /api endpoints).
final class OllamaClient {
    static let shared = OllamaClient()

    var baseURL = URL(string: "http://127.0.0.1:11434")!
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 900   // model load + long prompt eval can precede the first byte
        cfg.timeoutIntervalForResource = 60 * 60 * 12
        cfg.httpMaximumConnectionsPerHost = 16
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    // MARK: Requests

    private func request(_ path: String, method: String = "GET", body: Any? = nil, timeout: TimeInterval? = nil) -> URLRequest {
        var r = URLRequest(url: baseURL.appendingPathComponent(path))
        r.httpMethod = method
        if let timeout { r.timeoutInterval = timeout }
        if let body {
            // Sorted keys keep the tool list byte-identical between requests (see OpenAIClient), which prompt caches need.
            r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    private func json(_ req: URLRequest) async throws -> [String: Any] {
        let (data, resp) = try await session.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw OllamaError(message: (obj["error"] as? String) ?? "Ollama returned HTTP \(http.statusCode)")
        }
        return obj
    }

    func version() async throws -> String {
        let o = try await json(request("api/version", timeout: 3))
        return o["version"] as? String ?? "?"
    }

    func isReachable() async -> Bool { (try? await version()) != nil }

    func installedModels() async throws -> [OllamaModel] {
        let o = try await json(request("api/tags", timeout: 10))
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ((o["models"] as? [[String: Any]]) ?? []).map { m in
            let d = m["details"] as? [String: Any] ?? [:]
            return OllamaModel(
                name: m["name"] as? String ?? "",
                size: (m["size"] as? NSNumber)?.int64Value ?? 0,
                family: d["family"] as? String ?? "",
                parameterSize: d["parameter_size"] as? String ?? "",
                quantization: d["quantization_level"] as? String ?? "",
                contextLength: (d["context_length"] as? NSNumber)?.intValue,
                modifiedAt: (m["modified_at"] as? String).flatMap { iso.date(from: $0) }
            )
        }.sorted { $0.name < $1.name }
    }

    func details(of model: String) async throws -> ModelDetails {
        let o = try await json(request("api/show", method: "POST", body: ["model": model], timeout: 20))
        var d = ModelDetails()
        d.capabilities = Set((o["capabilities"] as? [String]) ?? [])
        let det = o["details"] as? [String: Any] ?? [:]
        d.parameterSize = det["parameter_size"] as? String ?? ""
        d.quantization = det["quantization_level"] as? String ?? ""
        d.family = det["family"] as? String ?? ""
        if let info = o["model_info"] as? [String: Any] {
            if let arch = info["general.architecture"] as? String, let n = info["\(arch).context_length"] as? NSNumber {
                d.contextLength = n.intValue
            } else if let k = info.keys.first(where: { $0.hasSuffix(".context_length") }), let n = info[k] as? NSNumber {
                d.contextLength = n.intValue
            }
        }
        if let t = o["thinking"] as? [String: Any], let vals = t["values"] as? [Any] {
            d.thinkingValues = vals.map { JSONValue(any: $0) }
        } else if d.capabilities.contains("thinking") {
            d.thinkingValues = [.bool(false), .bool(true)]
        }
        return d
    }

    func runningModels() async throws -> [RunningModel] {
        let o = try await json(request("api/ps", timeout: 5))
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ((o["models"] as? [[String: Any]]) ?? []).map { m in
            RunningModel(
                name: m["name"] as? String ?? "",
                size: (m["size"] as? NSNumber)?.int64Value ?? 0,
                sizeVRAM: (m["size_vram"] as? NSNumber)?.int64Value ?? 0,
                contextLength: (m["context_length"] as? NSNumber)?.intValue ?? 0,
                expiresAt: (m["expires_at"] as? String).flatMap { iso.date(from: $0) }
            )
        }
    }

    func delete(model: String) async throws {
        _ = try await json(request("api/delete", method: "DELETE", body: ["model": model], timeout: 30))
    }

    /// Load a model into memory without generating anything. `keepAlive` -1 keeps it until it is unloaded.
    func load(model: String, numCtx: Int, keepAlive: Any) async throws {
        _ = try await json(request("api/chat", method: "POST",
                                   body: ["model": model, "messages": [], "keep_alive": keepAlive, "stream": false,
                                          "options": ["num_ctx": numCtx]], timeout: 300))
    }

    /// Fire unload requests and wait briefly for them; for use while the app is quitting.
    func unloadNow(_ models: Set<String>) {
        guard !models.isEmpty else { return }
        let group = DispatchGroup()
        for m in models {
            var r = request("api/chat", method: "POST", body: ["model": m, "messages": [], "keep_alive": 0, "stream": false], timeout: 2)
            r.timeoutInterval = 2
            group.enter()
            URLSession.shared.dataTask(with: r) { _, _, _ in group.leave() }.resume()
        }
        _ = group.wait(timeout: .now() + 2)
    }

    /// Unload a model from memory immediately.
    func unload(model: String) async throws {
        _ = try await json(request("api/chat", method: "POST",
                                   body: ["model": model, "messages": [], "keep_alive": 0, "stream": false], timeout: 30))
    }

    // MARK: Streaming

    /// Streams newline-delimited JSON objects from a POST. Cancelling the consuming task closes the connection.
    private func ndjson(_ path: String, body: Any) -> AsyncThrowingStream<[String: Any], Error> {
        let req = request(path, method: "POST", body: body)
        let session = self.session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, resp) = try await session.bytes(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 200
                    for try await line in bytes.lines {
                        guard let data = line.data(using: .utf8),
                              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
                        if let err = obj["error"] as? String { throw OllamaError(message: err) }
                        continuation.yield(obj)
                    }
                    if status >= 400 { throw OllamaError(message: "Ollama returned HTTP \(status)") }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Download a model. Progress lines are per layer (keyed by `digest`).
    func pull(model: String) -> AsyncThrowingStream<PullProgress, Error> {
        let raw = ndjson("api/pull", body: ["model": model, "stream": true])
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await o in raw {
                        continuation.yield(PullProgress(
                            status: o["status"] as? String ?? "",
                            digest: o["digest"] as? String,
                            total: (o["total"] as? NSNumber)?.int64Value,
                            completed: (o["completed"] as? NSNumber)?.int64Value))
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Streamed chat completion. Tool calls arrive as complete objects.
    func chat(_ r: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        if MistralClient.isMistral(r.model) { return MistralClient.shared.chat(r) }
        if OpenAIClient.isRemote(r.model) { return OpenAIClient.shared.chat(r) }
        var options: [String: Any] = ["num_ctx": r.numCtx]
        if let t = r.temperature { options["temperature"] = t }
        if let n = r.numPredict { options["num_predict"] = n }
        var body: [String: Any] = [
            "model": r.model,
            "stream": true,
            "keep_alive": ChatRequest.pinned.contains(r.model) ? -1 : r.keepAlive as Any,
            "options": options,
            "messages": Self.wireMessages(r.messages),
        ]
        if !r.tools.isEmpty {
            body["tools"] = r.tools.map { t in
                ["type": "function",
                 "function": ["name": t.name, "description": t.summary, "parameters": t.parameters.any]] as [String: Any]
            }
        }
        if let think = r.think { body["think"] = think.any }
        if let f = r.format { body["format"] = f.any }

        let raw = ndjson("api/chat", body: body)
        return AsyncThrowingStream { continuation in
            let task = Task {
                var sawDone = false
                do {
                    for try await o in raw {
                        var chunk = ChatChunk()
                        if let m = o["message"] as? [String: Any] {
                            chunk.content = m["content"] as? String ?? ""
                            chunk.thinking = m["thinking"] as? String ?? ""
                            for tc in (m["tool_calls"] as? [[String: Any]]) ?? [] {
                                let f = tc["function"] as? [String: Any] ?? [:]
                                var args = JSONValue(any: f["arguments"])
                                // Some templates hand arguments back as a JSON string.
                                if case .string(let s) = args, let parsed = JSONValue.parse(s) { args = parsed }
                                if case .null = args { args = .object([:]) }
                                chunk.toolCalls.append(ToolCall(
                                    id: (tc["id"] as? String) ?? "call_\(UUID().uuidString.prefix(8).lowercased())",
                                    name: f["name"] as? String ?? "",
                                    arguments: args))
                            }
                        }
                        if (o["done"] as? Bool) == true {
                            sawDone = true
                            chunk.done = true
                            chunk.doneReason = o["done_reason"] as? String
                            let ns = 1_000_000_000.0
                            chunk.stats = GenStats(
                                promptTokens: (o["prompt_eval_count"] as? NSNumber)?.intValue ?? 0,
                                outputTokens: (o["eval_count"] as? NSNumber)?.intValue ?? 0,
                                evalSeconds: ((o["eval_duration"] as? NSNumber)?.doubleValue ?? 0) / ns,
                                totalSeconds: ((o["total_duration"] as? NSNumber)?.doubleValue ?? 0) / ns)
                        }
                        continuation.yield(chunk)
                    }
                    if !sawDone && !Task.isCancelled {
                        throw OllamaError(message: "The model stream ended unexpectedly.")
                    }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// One-shot, non-streamed completion (titles, summaries).
    func complete(_ r: ChatRequest) async throws -> String {
        var out = ""
        for try await c in chat(r) { out += c.content }
        return out
    }

    static func wireMessages(_ messages: [ChatMessage]) -> [[String: Any]] {
        // Reasoning text is only useful inside the tool loop of the current turn; older turns drop it.
        let lastUser = messages.lastIndex { $0.role == .user } ?? -1
        return messages.enumerated().map { i, m in
            var d: [String: Any] = ["role": m.role.rawValue, "content": m.content]
            if !m.images.isEmpty { d["images"] = m.images }
            switch m.role {
            case .assistant:
                if i > lastUser, !m.thinking.isEmpty { d["thinking"] = m.thinking }
                if !m.toolCalls.isEmpty {
                    d["tool_calls"] = m.toolCalls.enumerated().map { idx, tc in
                        ["id": tc.id, "type": "function",
                         "function": ["index": idx, "name": tc.name, "arguments": tc.arguments.any]] as [String: Any]
                    }
                }
            case .tool:
                if let n = m.toolName { d["tool_name"] = n }
                if let id = m.toolCallID { d["tool_call_id"] = id }
            default: break
            }
            return d
        }
    }
}

// MARK: - Server lifecycle

/// Starts `ollama serve` when no server is reachable, and stops it on quit if we started it.
final class OllamaServer {
    static let shared = OllamaServer()
    private var process: Process?
    private(set) var startedByApp = false

    static func findBinary() -> String? {
        let candidates = [
            "/opt/homebrew/bin/ollama", "/usr/local/bin/ollama",
            "/Applications/Ollama.app/Contents/Resources/ollama",
            NSHomeDirectory() + "/.local/bin/ollama",
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    enum State: Equatable { case running(version: String), missing, failed(String) }

    func ensureRunning() async -> State {
        if let v = try? await OllamaClient.shared.version() { return .running(version: v) }
        guard let bin = Self.findBinary() else { return .missing }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["serve"]
        var env = ProcessInfo.processInfo.environment
        // Halve KV-cache memory and avoid three large models resident at once on a 32 GB machine.
        env["OLLAMA_FLASH_ATTENTION"] = env["OLLAMA_FLASH_ATTENTION"] ?? "1"
        env["OLLAMA_KV_CACHE_TYPE"] = env["OLLAMA_KV_CACHE_TYPE"] ?? "q8_0"
        env["OLLAMA_MAX_LOADED_MODELS"] = env["OLLAMA_MAX_LOADED_MODELS"] ?? "2"
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failed(error.localizedDescription) }
        process = p
        startedByApp = true
        for _ in 0..<40 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if let v = try? await OllamaClient.shared.version() { return .running(version: v) }
            if !p.isRunning { break }
        }
        return .failed("ollama serve did not become reachable")
    }

    func stopIfOwned() {
        guard startedByApp, let p = process, p.isRunning else { return }
        p.terminate()
    }
}
