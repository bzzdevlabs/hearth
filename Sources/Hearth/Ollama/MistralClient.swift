import Foundation

/// A chat model the Mistral account can use, from GET /v1/models.
struct MistralModel: Hashable, Identifiable {
    var id: String
    var description: String = ""
    var contextLength: Int
    var tools: Bool
    var vision: Bool
    var reasoning: Bool
    var deprecation: String?
    /// Other ids of the same model ("mistral-large-latest").
    var aliases: [String] = []
}

/// Chat backend for Mistral's cloud API (https://api.mistral.ai/v1). Models are named "mistral://<model id>".
///
/// Unlike every other backend this one sends the conversation off the Mac, so it refuses to make any request
/// while offline mode is on, and it is only used for a role (session, helper, subagent) the user chose it for.
///
/// Where the API differs from OpenAI's chat format:
/// - reasoning arrives inside `delta.content` as an array of chunks, `{"type":"thinking","thinking":[{"type":"text",...}]}`,
///   then `{"type":"text","text":...}` chunks, then plain strings; earlier reasoning is sent back the same way;
/// - `reasoning_effort` accepts different values per model (some refuse "none", some accept only "none"/"high");
/// - unknown request fields are refused (no `stream_options`; the usage comes with the last chunk anyway);
/// - tool messages carry the function `name`; tool-call ids have been required to be 9 letters or digits;
/// - `tool_choice` adds "any"; free accounts without API credit get HTTP 402.
final class MistralClient {
    static let shared = MistralClient()
    static let prefix = "mistral://"
    static let defaultBaseURL = "https://api.mistral.ai/v1"

    /// Set from Settings: no request of any kind is made while this is true.
    nonisolated(unsafe) static var offline = false

    static func isMistral(_ model: String) -> Bool { model.hasPrefix(prefix) }
    static func modelID(_ model: String) -> String { isMistral(model) ? String(model.dropFirst(prefix.count)) : model }
    static func name(_ id: String) -> String { prefix + id }

    /// Shown once in a session before its first message to Mistral, and under the prompt while a Mistral model is selected.
    static let privacyNote = "This conversation, the files the model reads and the results of its tools are sent to Mistral's servers (cloud, not this Mac)."
    static let noKey = "No Mistral API key is set: add one in Settings → General → Mistral, or choose a local model."
    static let offlineRefusal = "Offline mode is on, so nothing is sent to Mistral: choose a local model, or turn offline mode off in Settings."

    /// API base: the public API, or `--mistral-url` for tests (https anywhere, plain http only to this Mac). Nil = refused URL.
    static let baseURL: String? = {
        guard let raw = ProcessInfo.processInfo.arguments.firstIndex(of: "--mistral-url").flatMap({ i -> String? in
            let a = ProcessInfo.processInfo.arguments
            return i + 1 < a.count ? a[i + 1] : nil
        }) else { return defaultBaseURL }
        return validatedBase(raw)
    }()

    static func validatedBase(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        guard let url = URL(string: s), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let local = host == "localhost" || host == "127.0.0.1"
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        if !s.hasSuffix("/v1") { s += "/v1" }
        return s
    }

    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 300
        cfg.timeoutIntervalForResource = 60 * 60 * 2
        cfg.waitsForConnectivity = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        session = URLSession(configuration: cfg)
    }

    private func request(_ path: String, key: String, body: Any? = nil, timeout: TimeInterval? = nil) throws -> URLRequest {
        if Self.offline { throw OllamaError(message: Self.offlineRefusal) }
        guard let base = Self.baseURL, let url = URL(string: base + "/" + path) else {
            throw OllamaError(message: "The Mistral address given with --mistral-url was refused: use https, or http only to localhost.")
        }
        var r = URLRequest(url: url)
        if let timeout { r.timeoutInterval = timeout }
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            r.httpMethod = "POST"
            r.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    private static func requireKey() throws -> String {
        guard let key = MistralKey.current() else {
            throw OllamaError(message: noKey)
        }
        return key
    }

    // MARK: Models

    /// The chat models the key can use (one entry per model: aliases such as "-latest" are folded into it).
    func models(key: String? = nil) async throws -> [MistralModel] {
        let key = try key ?? Self.requireKey()
        let req = try request("models", key: key, timeout: 15)
        let data: Data, resp: URLResponse
        do { (data, resp) = try await session.data(for: req) } catch { throw Self.networkError(error) }
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 200
        if status >= 400 { throw Self.httpError(status: status, body: data, model: nil) }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return Self.parseModels((obj["data"] as? [[String: Any]]) ?? [])
    }

    static func parseModels(_ cards: [[String: Any]]) -> [MistralModel] {
        var out: [MistralModel] = []
        var seen: Set<String> = []
        // A model is listed once per alias; keep the card whose id is the model's own name first.
        let ordered: [[String: Any]] = cards.sorted { (a: [String: Any], b: [String: Any]) -> Bool in
            let ownA = (a["id"] as? String) == (a["name"] as? String)
            let ownB = (b["id"] as? String) == (b["name"] as? String)
            if ownA != ownB { return ownA }
            return ((a["id"] as? String) ?? "") < ((b["id"] as? String) ?? "")
        }
        for card in ordered {
            guard let id = card["id"] as? String, !id.isEmpty, !seen.contains(id) else { continue }
            let caps = card["capabilities"] as? [String: Any] ?? [:]
            guard (caps["completion_chat"] as? Bool) == true else { continue }
            if (card["archived"] as? Bool) == true { continue }
            let aliases = (card["aliases"] as? [String]) ?? []
            seen.insert(id)
            for a in aliases { seen.insert(a) }
            out.append(MistralModel(
                id: id,
                description: card["description"] as? String ?? "",
                contextLength: (card["max_context_length"] as? NSNumber)?.intValue ?? 32_768,
                tools: (caps["function_calling"] as? Bool) ?? false,
                vision: (caps["vision"] as? Bool) ?? false,
                reasoning: (caps["reasoning"] as? Bool) ?? false,
                deprecation: card["deprecation"] as? String,
                aliases: aliases.filter { $0 != id }))
        }
        return out.sorted { $0.id < $1.id }
    }

    /// What Hearth knows about a Mistral model for its tools, reasoning and context accounting.
    static func details(_ m: MistralModel?) -> ModelDetails {
        guard let m else {
            return ModelDetails(capabilities: ["completion", "tools"], contextLength: 32_768, family: "Mistral")
        }
        var caps: Set<String> = ["completion"]
        if m.tools { caps.insert("tools") }
        if m.vision { caps.insert("vision") }
        if m.reasoning { caps.insert("thinking") }
        let levels: [JSONValue] = m.reasoning ? [.string("none"), .string("low"), .string("medium"), .string("high")] : []
        return ModelDetails(capabilities: caps, contextLength: m.contextLength, thinkingValues: levels, family: "Mistral")
    }

    // MARK: Chat

    /// Reasoning levels a model refused in this launch, so the request is not refused again.
    private let lock = NSLock()
    nonisolated(unsafe) private var plainModels: Set<String> = []

    private func isPlain(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return plainModels.contains(id) }
    private func markPlain(_ id: String) { lock.lock(); plainModels.insert(id); lock.unlock() }

    func body(_ r: ChatRequest, plain: Bool) -> [String: Any] {
        let id = Self.modelID(r.model)
        var body: [String: Any] = [
            "model": id,
            "stream": true,
            "messages": Self.wireMessages(r.messages, replayThinking: !plain),
        ]
        if !r.tools.isEmpty {
            body["tools"] = r.tools.map { t in
                ["type": "function",
                 "function": ["name": t.name, "description": t.summary, "parameters": t.parameters.any]] as [String: Any]
            }
        }
        if let t = r.temperature { body["temperature"] = t }
        if let n = r.numPredict { body["max_tokens"] = n }
        if !plain {
            if case .string(let level)? = r.think { body["reasoning_effort"] = level }
            if case .bool(false)? = r.think { body["reasoning_effort"] = "none" }
            if case .bool(true)? = r.think { body["reasoning_effort"] = "high" }
        }
        if let f = r.format {
            if case .object = f {
                body["response_format"] = ["type": "json_schema",
                                            "json_schema": ["name": "answer", "schema": f.any, "strict": false] as [String: Any]] as [String: Any]
            } else {
                body["response_format"] = ["type": "json_object"]
            }
        }
        return body
    }

    /// Streamed chat completion (server-sent events). Tool-call pieces are assembled and delivered with the final chunk.
    /// A 429 (or 503) is retried twice, after the wait the server asks for, with a status line for the session.
    func chat(_ r: ChatRequest) -> AsyncThrowingStream<ChatChunk, Error> {
        let session = self.session
        let id = Self.modelID(r.model)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let key = try Self.requireKey()
                    var plain = self.isPlain(id)
                    var waits = 0
                    var simplified = false
                    while true {
                        try Task.checkCancellation()
                        let req = try self.request("chat/completions", key: key, body: self.body(r, plain: plain))
                        let outcome = try await Self.stream(req, session: session, model: id, continuation: continuation)
                        switch outcome {
                        case .done:
                            continuation.finish()
                            return
                        case .retry(let seconds, let status):
                            guard waits < 2 else {
                                throw OllamaError(message: status == 429
                                    ? "Mistral's rate limit for this key was reached (HTTP 429) and had not cleared after two waits. Try again in a minute, or look at your plan's limits in Mistral's console."
                                    : "Mistral's servers are busy (HTTP \(status)) and did not recover after two waits. Try again in a moment.")
                            }
                            waits += 1
                            var note = ChatChunk()
                            note.status = "Mistral asks to wait (\(status == 429 ? "rate limit" : "busy")): retrying in \(seconds) s…"
                            continuation.yield(note)
                            try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                        case .refusedReasoning(let message):
                            // A model that refuses the reasoning level or the replayed reasoning: send it once more without them.
                            guard !simplified, !plain else { throw OllamaError(message: message) }
                            simplified = true
                            plain = true
                            self.markPlain(id)
                        }
                    }
                } catch {
                    continuation.finish(throwing: Self.isCancel(error) ? CancellationError() : Self.networkError(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private enum Outcome { case done, retry(seconds: Int, status: Int), refusedReasoning(String) }

    private static func stream(_ req: URLRequest, session: URLSession, model: String,
                               continuation: AsyncThrowingStream<ChatChunk, Error>.Continuation) async throws -> Outcome {
        let started = Date()
        var firstToken: Date?
        var calls = ToolCallAssembler()
        var usage: [String: Any] = [:]
        var finish: String?
        let (bytes, resp) = try await session.bytes(for: req)
        let http = resp as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        if status >= 400 {
            var errorBody = Data()
            for try await b in bytes {
                errorBody.append(b)
                if errorBody.count > 64_000 { break }
            }
            if status == 429 || status == 503 {
                let header = http?.value(forHTTPHeaderField: "Retry-After").flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                return .retry(seconds: min(max(header ?? 5, 1), 60), status: status)
            }
            let error = httpError(status: status, body: errorBody, model: model)
            let text = error.message.lowercased()
            if status == 400 || status == 422, text.contains("reasoning") || text.contains("thinking") {
                return .refusedReasoning(error.message)
            }
            throw error
        }
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let data = payload.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { continue }
            if obj["choices"] == nil, (obj["object"] as? String) == "error" || obj["message"] != nil || obj["error"] != nil {
                throw OllamaError(message: "Mistral stopped the answer: " + errorText(obj))
            }
            if let u = obj["usage"] as? [String: Any] { usage = u }
            var chunk = ChatChunk()
            for choice in (obj["choices"] as? [[String: Any]]) ?? [] {
                let delta = choice["delta"] as? [String: Any] ?? [:]
                let parts = contentParts(delta["content"])
                chunk.content += parts.text
                chunk.thinking += parts.thinking
                for tc in (delta["tool_calls"] as? [[String: Any]]) ?? [] {
                    calls.add(tc)
                    chunk.toolName = calls.lastName
                    chunk.toolChars = calls.totalChars
                    chunk.toolPath = calls.lastPath
                }
                if let reason = choice["finish_reason"] as? String { finish = reason }
            }
            if firstToken == nil, !chunk.content.isEmpty || !chunk.thinking.isEmpty || !calls.isEmpty { firstToken = Date() }
            if !chunk.content.isEmpty || !chunk.thinking.isEmpty || chunk.toolName != nil { continuation.yield(chunk) }
        }
        if Task.isCancelled { throw CancellationError() }
        if finish == "error" { throw OllamaError(message: "Mistral stopped the answer with an error. Send the message again.") }
        if finish == nil && usage.isEmpty {
            throw OllamaError(message: "The answer from Mistral ended unexpectedly (the connection may have dropped). Send the message again.")
        }
        var last = ChatChunk()
        last.done = true
        switch finish {
        case "tool_calls": last.doneReason = "stop"
        case "model_length": last.doneReason = "length"
        default: last.doneReason = finish
        }
        last.toolCalls = calls.toolCalls()
        let now = Date()
        last.stats = GenStats(
            promptTokens: (usage["prompt_tokens"] as? NSNumber)?.intValue ?? 0,
            outputTokens: (usage["completion_tokens"] as? NSNumber)?.intValue ?? 0,
            evalSeconds: now.timeIntervalSince(firstToken ?? now),
            totalSeconds: now.timeIntervalSince(started))
        continuation.yield(last)
        return .done
    }

    /// `delta.content` is a string, or an array of chunks: text, and reasoning as `{"type":"thinking","thinking":[...]}`.
    static func contentParts(_ value: Any?) -> (text: String, thinking: String) {
        if let s = value as? String { return (s, "") }
        guard let items = value as? [[String: Any]] else { return ("", "") }
        var text = "", thinking = ""
        for item in items {
            switch item["type"] as? String {
            case "text": text += item["text"] as? String ?? ""
            case "thinking":
                if let s = item["thinking"] as? String { thinking += s }
                for inner in (item["thinking"] as? [[String: Any]]) ?? [] { thinking += inner["text"] as? String ?? "" }
            default: break
            }
        }
        return (text, thinking)
    }

    // MARK: Messages

    static func wireMessages(_ messages: [ChatMessage], replayThinking: Bool) -> [[String: Any]] {
        // Mistral asks for the reasoning of the turn in progress to be sent back with the assistant message.
        let lastUser = messages.lastIndex { $0.role == .user } ?? -1
        var out: [[String: Any]] = []
        for (i, m) in messages.enumerated() {
            switch m.role {
            case .assistant:
                if m.content == privacyNote { continue }
                if m.content.isEmpty && m.toolCalls.isEmpty && m.thinking.isEmpty { continue }
                var d: [String: Any] = ["role": "assistant"]
                if replayThinking, i > lastUser, !m.thinking.isEmpty {
                    var parts: [[String: Any]] = [["type": "thinking", "thinking": [["type": "text", "text": m.thinking]]]]
                    if !m.content.isEmpty { parts.append(["type": "text", "text": m.content]) }
                    d["content"] = parts
                } else {
                    d["content"] = m.content
                }
                if !m.toolCalls.isEmpty {
                    d["tool_calls"] = m.toolCalls.map { tc in
                        ["id": wireID(tc.id), "type": "function",
                         "function": ["name": tc.name, "arguments": tc.arguments.jsonString()]] as [String: Any]
                    }
                }
                if d["content"] as? String == "", m.toolCalls.isEmpty { continue }
                out.append(d)
            case .tool:
                var d: [String: Any] = ["role": "tool", "tool_call_id": wireID(m.toolCallID ?? ""), "content": m.content]
                if let n = m.toolName { d["name"] = n }
                out.append(d)
            case .user, .system:
                if m.images.isEmpty || m.role == .system {
                    out.append(["role": m.role.rawValue, "content": m.content])
                    continue
                }
                var parts: [[String: Any]] = m.content.isEmpty ? [] : [["type": "text", "text": m.content]]
                for b64 in m.images {
                    parts.append(["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\(b64)"]])
                }
                out.append(["role": "user", "content": parts])
            }
        }
        return out
    }

    /// Tool-call ids as Mistral accepts them (nine letters or digits). Ids Mistral gave keep their form; others (from a
    /// local model earlier in the session) are mapped to a stable nine-character id, the same for the call and its result.
    static func wireID(_ id: String) -> String {
        if id.count == 9, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) { return id }
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 { hash = (hash ^ UInt64(b)) &* 0x100_0000_01b3 }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
        var s = ""
        for _ in 0..<9 {
            s.append(alphabet[Int(hash % 62)])
            hash /= 62
            if hash == 0 { hash = 0x9e37_79b9_7f4a_7c15 }
        }
        return s
    }

    // MARK: Errors

    static func isCancel(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let u = error as? URLError, u.code == .cancelled { return true }
        return false
    }

    static func networkError(_ error: Error) -> Error {
        guard let u = error as? URLError else { return error }
        switch u.code {
        case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .timedOut,
             .internationalRoamingOff, .dataNotAllowed:
            return OllamaError(message: "Cannot reach Mistral's servers (\(u.localizedDescription)). Check the network connection and send the message again.")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            return OllamaError(message: "The secure connection to Mistral's servers failed (\(u.localizedDescription)). Nothing was sent.")
        default:
            return error
        }
    }

    /// The `message` of an error body, whatever its shape (`message`, `detail` list, or `error.message`).
    static func errorText(_ obj: [String: Any]) -> String {
        if let m = obj["message"] as? String { return m }
        if let e = obj["error"] as? [String: Any], let m = e["message"] as? String { return m }
        if let e = obj["error"] as? String { return e }
        if let d = obj["detail"] as? String { return d }
        if let d = obj["detail"] as? [[String: Any]] {
            return d.compactMap { $0["msg"] as? String }.joined(separator: "; ")
        }
        if let m = obj["message"], let data = try? JSONSerialization.data(withJSONObject: m), let s = String(data: data, encoding: .utf8) { return s }
        return ""
    }

    static func httpError(status: Int, body: Data, model: String?) -> OllamaError {
        let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        var detail = errorText(obj).trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty { detail = String(data: body.prefix(300), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        let lower = detail.lowercased()
        let which = model.map { "“\($0)”" } ?? "this model"
        switch status {
        case 401:
            return OllamaError(message: "Mistral refused the API key (HTTP 401). Check it, or paste a new one, in Settings → General → Mistral.")
        case 402:
            return OllamaError(message: "The Mistral account of this key cannot use the API yet (HTTP 402): API requests need pay-as-you-go credit or a paid plan in Mistral's console.")
        case 403:
            return OllamaError(message: "This Mistral key has no access to \(which) (HTTP 403). Choose another Mistral model, or check the key's workspace in Mistral's console.")
        case 404:
            return OllamaError(message: "Mistral does not offer \(which) to this key (HTTP 404). Refresh the list in Settings → General → Mistral and choose another model.")
        case 400, 413, 422:
            if lower.contains("too large for model") || lower.contains("context length") || lower.contains("maximum context") || status == 413 {
                return OllamaError(message: "The conversation is longer than \(which) accepts. Start a new session, or choose a model with a longer context.\n\nMistral: \(detail)")
            }
            return OllamaError(message: "Mistral refused the request (HTTP \(status)): \(detail)")
        default:
            if status >= 500 {
                return OllamaError(message: "Mistral's servers returned an error (HTTP \(status)). Try again in a moment." + (detail.isEmpty ? "" : "\n\nMistral: \(detail)"))
            }
            return OllamaError(message: "Mistral returned HTTP \(status)" + (detail.isEmpty ? "." : ": \(detail)"))
        }
    }

    // MARK: Names

    /// "mistral-large-latest" -> "Mistral Large", "mistral-large-4-0" -> "Mistral Large 4.0", "codestral-2508" -> "Codestral 25.08".
    static func readableName(_ id: String) -> String {
        let tokens = id.split(separator: "-").map(String.init)
        var words: [String] = []
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            i += 1
            let lower = t.lowercased()
            if lower == "latest" || lower == "labs" { continue }
            if lower == "zai" { words.append("Z.ai"); continue }
            if t.count == 4, t.allSatisfy(\.isNumber) {
                words.append("\(t.prefix(2)).\(t.suffix(2))")
                continue
            }
            if t.count <= 2, t.allSatisfy(\.isNumber) {
                // "4-0" -> "4.0", "3-5" -> "3.5"
                var number = t
                while i < tokens.count, tokens[i].count <= 2, tokens[i].allSatisfy(\.isNumber) {
                    number += "." + tokens[i]
                    i += 1
                }
                words.append(number)
                continue
            }
            if lower.range(of: #"^\d+(\.\d+)?b$"#, options: .regularExpression) != nil { words.append(t.uppercased()); continue }
            if ["glm", "ocr", "tts"].contains(lower) { words.append(t.uppercased()); continue }
            words.append(t == lower ? lower.prefix(1).uppercased() + lower.dropFirst() : t)
        }
        return words.isEmpty ? id : words.joined(separator: " ")
    }
}

/// Assembles tool calls from stream pieces. Mistral sends a call whole or in pieces; several calls may share one delta,
/// and the `index` is not always given, so a new `id` starts a new call.
struct ToolCallAssembler {
    private var slots: [(index: Int?, id: String, name: String, args: String)] = []

    var isEmpty: Bool { slots.isEmpty }
    var lastName: String? { slots.last?.name }
    var totalChars: Int { slots.reduce(0) { $0 + $1.args.count } }
    var lastPath: String? {
        guard let args = slots.last?.args,
              let r = args.range(of: #""(?:path|file_path)"\s*:\s*"([^"]+)""#, options: .regularExpression) else { return nil }
        return String(args[r]).components(separatedBy: "\"").dropLast().last
    }

    mutating func add(_ tc: [String: Any]) {
        let index = (tc["index"] as? NSNumber)?.intValue
        let id = (tc["id"] as? String) ?? ""
        let f = tc["function"] as? [String: Any] ?? [:]
        let name = f["name"] as? String ?? ""
        var piece = ""
        if let s = f["arguments"] as? String { piece = s }
        else if let o = f["arguments"], !(o is NSNull), let data = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) {
            piece = String(data: data, encoding: .utf8) ?? ""
        }
        var slot: Int?
        if !id.isEmpty {
            slot = slots.lastIndex { $0.id == id }
            // A piece with a new id is a new call, unless the open call at that index has no id yet.
            if slot == nil, let index, let open = slots.lastIndex(where: { $0.index == index && $0.id.isEmpty }) { slot = open }
        } else if let index {
            slot = slots.lastIndex { $0.index == index }
        } else if !slots.isEmpty {
            slot = slots.count - 1
        }
        if let s = slot {
            if !id.isEmpty { slots[s].id = id }
            // Some servers repeat the whole name with each piece.
            if !name.isEmpty, slots[s].name != name { slots[s].name += name }
            slots[s].args += piece
        } else {
            slots.append((index: index, id: id, name: name, args: piece))
        }
    }

    func toolCalls() -> [ToolCall] {
        slots.map { c -> ToolCall in
            var args = JSONValue.parse(c.args) ?? (c.args.trimmingCharacters(in: .whitespaces).isEmpty ? .object([:]) : .string(c.args))
            if case .null = args { args = .object([:]) }
            let id = c.id.isEmpty ? MistralClient.wireID(UUID().uuidString) : c.id
            return ToolCall(id: id, name: c.name, arguments: args)
        }
    }
}
