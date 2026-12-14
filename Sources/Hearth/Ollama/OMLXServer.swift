import Foundation

/// A model held by the built-in MLX server.
struct MLXModel: Hashable {
    var id: String
    var estimatedBytes: Int64
    var loadedBytes: Int64
    var loaded: Bool
    var loading: Bool
    var pinned: Bool
    var contextLength: Int?
    var vision: Bool
}

struct MLXDownload: Hashable {
    var taskID: String
    var repo: String
    var status: String          // pending, downloading, completed, failed, cancelled, paused
    var total: Int64
    var downloaded: Int64
    var bytesPerSecond: Double
    var error: String?
}

/// Hearth's own oMLX server (https://github.com/jundot/omlx): MLX models on Apple Silicon, served
/// with an OpenAI-compatible API plus an admin API. Hearth starts it with its own data folder, port
/// and key, so it never touches an oMLX the user runs themself, and stops it on quit.
/// Models served by it are named "mlx://<model id>" inside Hearth.
final class OMLXServer {
    static let shared = OMLXServer()
    static let prefix = "mlx://"
    static let port = 11435
    static var baseURL: String { "http://127.0.0.1:\(port)" }

    /// Set from Settings before the server starts.
    nonisolated(unsafe) static var apiKey = ""
    nonisolated(unsafe) static var cacheGB = 4

    static var dataDirectory: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".hearth/omlx") }
    static var modelDirectory: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".hearth/models") }

    static func isMLX(_ model: String) -> Bool { model.hasPrefix(prefix) }
    static func name(_ id: String) -> String { prefix + id }

    enum State: Equatable { case running, missing, stopped, failed(String) }

    private var process: Process?
    private(set) var startedByApp = false
    private let session: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 600     // loading a 14 GB model answers only when it is done
        cfg.waitsForConnectivity = false
        session = URLSession(configuration: cfg)
    }

    static func findBinary() -> String? {
        ["/opt/homebrew/bin/omlx", "/usr/local/bin/omlx", NSHomeDirectory() + "/.local/bin/omlx"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { findBinary() != nil }

    /// True when there is at least one model folder to serve.
    static var hasModels: Bool {
        let items = (try? FileManager.default.contentsOfDirectory(at: modelDirectory, includingPropertiesForKeys: nil)) ?? []
        return items.contains { FileManager.default.fileExists(atPath: $0.appendingPathComponent("config.json").path) }
    }

    // MARK: Lifecycle

    private func reachable() async -> Bool { (try? await models()) != nil }

    func ensureRunning() async -> State {
        if await reachable() { return .running }
        guard let bin = Self.findBinary() else { return .missing }
        if let p = process, p.isRunning { p.terminate() }
        try? FileManager.default.createDirectory(at: Self.dataDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: Self.modelDirectory, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["serve",
                       "--base-path", Self.dataDirectory.path,
                       "--model-dir", Self.modelDirectory.path,
                       "--host", "127.0.0.1", "--port", String(Self.port),
                       "--headless",
                       "--api-key", Self.apiKey,
                       // oMLX keeps processed prompts on disk to resume conversations fast; its default limit is 100 GB.
                       "--paged-ssd-cache-max-size", "\(max(1, Self.cacheGB))GB"]
        p.currentDirectoryURL = Self.dataDirectory
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return .failed(error.localizedDescription) }
        process = p
        startedByApp = true
        for _ in 0..<120 {
            try? await Task.sleep(nanoseconds: 250_000_000)
            if await reachable() { return .running }
            if !p.isRunning { return .failed("The MLX server stopped while starting (port \(Self.port) in use by something else?).") }
        }
        return .failed("The MLX server did not become reachable.")
    }

    func stopIfOwned() {
        guard startedByApp, let p = process, p.isRunning else { return }
        p.terminate()
    }

    // MARK: Admin API

    private func request(_ path: String, method: String = "GET", body: Any? = nil, timeout: TimeInterval? = nil) -> URLRequest {
        var r = URLRequest(url: URL(string: Self.baseURL + path)!)
        r.httpMethod = method
        if let timeout { r.timeoutInterval = timeout }
        r.setValue("Bearer \(Self.apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            r.httpBody = try? JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    @discardableResult
    private func json(_ req: URLRequest) async throws -> [String: Any] {
        let (data, resp) = try await session.data(for: req)
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            let detail = (obj["detail"] as? String) ?? ((obj["error"] as? [String: Any])?["message"] as? String)
            throw OllamaError(message: detail ?? "The MLX server returned HTTP \(http.statusCode)")
        }
        return obj
    }

    private static func path(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? id
    }

    func models() async throws -> [MLXModel] {
        let o = try await json(request("/admin/api/models", timeout: 4))
        return ((o["models"] as? [[String: Any]]) ?? []).compactMap { m in
            guard let id = m["id"] as? String, (m["is_hidden"] as? Bool) != true else { return nil }
            return MLXModel(
                id: id,
                estimatedBytes: (m["estimated_size"] as? NSNumber)?.int64Value ?? 0,
                loadedBytes: (m["actual_size"] as? NSNumber)?.int64Value ?? 0,
                loaded: m["loaded"] as? Bool ?? false,
                loading: m["is_loading"] as? Bool ?? false,
                pinned: m["pinned"] as? Bool ?? false,
                contextLength: (m["model_context_length"] as? NSNumber)?.intValue,
                vision: (m["model_type"] as? String) == "vlm")
        }.sorted { $0.id < $1.id }
    }

    func load(_ id: String) async throws { try await json(request("/admin/api/models/\(Self.path(id))/load", method: "POST")) }
    func unload(_ id: String) async throws { try await json(request("/admin/api/models/\(Self.path(id))/unload", method: "POST", timeout: 60)) }

    /// A pinned model is never evicted or timed out by the server.
    func setPinned(_ id: String, _ pinned: Bool) async throws {
        try await json(request("/admin/api/models/\(Self.path(id))/settings", method: "PUT", body: ["is_pinned": pinned], timeout: 20))
    }

    func delete(_ id: String) async throws {
        try await json(request("/admin/api/hf/models/\(Self.path(id))", method: "DELETE", timeout: 120))
    }

    /// Starts downloading a Hugging Face repository into the model folder.
    func startDownload(repo: String) async throws -> String {
        let o = try await json(request("/admin/api/hf/download", method: "POST", body: ["repo_id": repo], timeout: 60))
        guard let id = (o["task"] as? [String: Any])?["task_id"] as? String else { throw OllamaError(message: "The MLX server did not start the download.") }
        return id
    }

    func downloads() async throws -> [MLXDownload] {
        let o = try await json(request("/admin/api/hf/tasks", timeout: 6))
        return ((o["tasks"] as? [[String: Any]]) ?? []).map { t in
            MLXDownload(taskID: t["task_id"] as? String ?? "", repo: t["repo_id"] as? String ?? "",
                        status: t["status"] as? String ?? "",
                        total: (t["total_size"] as? NSNumber)?.int64Value ?? 0,
                        downloaded: (t["downloaded_size"] as? NSNumber)?.int64Value ?? 0,
                        bytesPerSecond: (t["speed_bps"] as? NSNumber)?.doubleValue ?? 0,
                        error: (t["error"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    func cancelDownload(_ taskID: String) async {
        _ = try? await json(request("/admin/api/hf/cancel/\(taskID)", method: "POST", timeout: 20))
        _ = try? await json(request("/admin/api/hf/task/\(taskID)", method: "DELETE", timeout: 20))
    }
}
