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
    nonisolated(unsafe) static var memoryGuard = "balanced"
    nonisolated(unsafe) static var offline = false

    static var dataDirectory: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".hearth/omlx") }
    /// Models for every account on this Mac. When this folder exists it is the one served, in place of the
    /// account's own: one copy of a 13 GB model then serves all accounts. Whoever owns it manages it.
    static let sharedModelDirectory = URL(fileURLWithPath: "/Users/Shared/Hearth/models")
    static var modelDirectory: URL {
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: sharedModelDirectory.path, isDirectory: &isFolder), isFolder.boolValue {
            return sharedModelDirectory
        }
        return URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".hearth/models")
    }
    /// False when the models are shared and belong to another account: this one can use them, not change them.
    static var canChangeModels: Bool {
        let path = modelDirectory.path
        return !FileManager.default.fileExists(atPath: path) || FileManager.default.isWritableFile(atPath: path)
    }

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

    /// The oMLX command to run. The oMLX app comes first: its build includes the native Metal kernels, which the
    /// Homebrew build only has when built with full Xcode. Measured on an M1 Pro with Qwen4-35B-A3B: same decoding
    /// speed, prompts read 45 to 65% faster (181 -> 263 tokens/s at 5k tokens, 160 -> 263 at 10k).
    static func findBinary() -> String? {
        ["/Applications/oMLX.app/Contents/MacOS/omlx-cli", NSHomeDirectory() + "/Applications/oMLX.app/Contents/MacOS/omlx-cli",
         "/opt/homebrew/bin/omlx", "/usr/local/bin/omlx", NSHomeDirectory() + "/.local/bin/omlx"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static var isInstalled: Bool { findBinary() != nil }

    /// True when the server can hold a model to a JSON schema. The oMLX app ships the grammar library; a
    /// Homebrew build has it only when installed with its grammar extra, and refuses such requests without it.
    static let enforcesSchemas: Bool = findBinary()?.contains(".app/Contents/") ?? false

    /// True when there is at least one model folder to serve.
    static var hasModels: Bool {
        // A model sits directly in the folder or one level down, under its publisher's name.
        let fm = FileManager.default
        func holdsModel(_ url: URL) -> Bool { fm.fileExists(atPath: url.appendingPathComponent("config.json").path) }
        let items = (try? fm.contentsOfDirectory(at: modelDirectory, includingPropertiesForKeys: nil)) ?? []
        return items.contains { item in
            holdsModel(item) || ((try? fm.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)) ?? []).contains(where: holdsModel)
        }
    }

    // MARK: Lifecycle

    private func reachable() async -> Bool { (try? await models()) != nil }

    static let heldByAnotherAccount = "Another account on this Mac has Hearth open, and its model server holds the models in memory. Quit Hearth in that account, then try again."

    /// True when some server answers on the port, whatever it thinks of our key.
    private func portAnswers() async -> Bool {
        var r = URLRequest(url: URL(string: Self.baseURL + "/v1/models")!)
        r.timeoutInterval = 2
        return ((try? await session.data(for: r))?.1 as? HTTPURLResponse) != nil
    }

    func ensureRunning() async -> State {
        if await reachable() { return .running }
        guard let bin = Self.findBinary() else { return .missing }
        // A server that answers but refuses our key belongs to another account that has Hearth open: a second
        // one cannot take the port, and would not find the memory for its models either.
        if await portAnswers() {
            return .failed(Self.heldByAnotherAccount)
        }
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
                       "--paged-ssd-cache-max-size", "\(max(1, Self.cacheGB))GB",
                       // How much memory stays free for other apps; a tighter reserve lets a large model run next to them.
                       "--memory-guard", ["safe", "balanced", "aggressive"].contains(Self.memoryGuard) ? Self.memoryGuard : "balanced"]
        if Self.offline {
            // The server only ever serves folders that are already on disk; these keep its libraries from
            // looking anything up (model metadata, telemetry) when there is no network, or when none is wanted.
            var env = ProcessInfo.processInfo.environment
            for (k, v) in ["HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_DATASETS_OFFLINE": "1",
                           "HF_HUB_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1"] { env[k] = v }
            p.environment = env
        }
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

    /// Whether the running server has its native kernels (nil when it does not say).
    func nativeKernels() async -> Bool? {
        guard let o = try? await json(request("/api/status", timeout: 4)), let k = o["custom_kernels"] as? [String: Any], !k.isEmpty else { return nil }
        return k.values.contains { ($0 as? [String: Any])?["available"] as? Bool == true }
    }

    /// Two large models do not fit side by side: the server refuses the second one rather than evict the first.
    /// Before a model that is not loaded is used, unload the others (pinned ones included) when the pair would
    /// take more than 60% of this Mac's memory (a small helper model next to a large one stays).
    func makeRoom(for id: String) async {
        guard var all = try? await models() else { return }
        // A pinned model is loaded as the server starts: let that finish, or it lands after this check.
        var waited = 0
        while waited < 90, all.contains(where: { $0.loading && $0.id != id }) {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            waited += 1
            all = (try? await models()) ?? all
        }
        guard let wanted = all.first(where: { $0.id == id }), !wanted.loaded, !wanted.loading else { return }
        let others = all.filter { $0.loaded && $0.id != id }
        let held = others.reduce(Int64(0)) { $0 + max($1.loadedBytes, $1.estimatedBytes) }
        guard !others.isEmpty, held + wanted.estimatedBytes > Int64(Double(ProcessInfo.processInfo.physicalMemory) * 0.6) else { return }
        for m in others { try? await unload(m.id) }
    }

    func load(_ id: String) async throws { try await json(request("/admin/api/models/\(Self.path(id))/load", method: "POST")) }
    func unload(_ id: String) async throws { try await json(request("/admin/api/models/\(Self.path(id))/unload", method: "POST", timeout: 60)) }

    /// A pinned model is never evicted or timed out by the server.
    func setPinned(_ id: String, _ pinned: Bool) async throws {
        try await json(request("/admin/api/models/\(Self.path(id))/settings", method: "PUT", body: ["is_pinned": pinned], timeout: 20))
    }

    // MARK: Tuning

    /// What a model folder tells about the model, as far as tuning needs to know.
    struct Traits: Equatable {
        var modelType = ""
        /// The folder ships Python code (tokenizer, chat format) that the server only runs when told to trust it.
        var shipsCode = false
        /// The checkpoint contains a multi-token-prediction head.
        var hasMTP = false
    }

    /// The folder of a model: directly in the model directory or one level down (<organisation>/<model>).
    static func folder(of id: String) -> URL? {
        let fm = FileManager.default
        var candidates = [modelDirectory.appendingPathComponent(id)]
        for org in (try? fm.contentsOfDirectory(at: modelDirectory, includingPropertiesForKeys: nil)) ?? [] {
            candidates.append(org.appendingPathComponent(id))
        }
        return candidates.first { fm.fileExists(atPath: $0.appendingPathComponent("config.json").path) }
    }

    static func traits(of id: String) -> Traits? {
        guard let dir = folder(of: id),
              let data = try? Data(contentsOf: dir.appendingPathComponent("config.json")),
              let cfg = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var t = Traits()
        t.modelType = cfg["model_type"] as? String ?? ""
        let text = cfg["text_config"] as? [String: Any] ?? cfg
        t.hasMTP = text["mtp"] != nil || ((text["mtp_num_hidden_layers"] as? NSNumber)?.intValue ?? 0) > 0
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        t.shipsCode = files.contains { $0.hasSuffix(".py") }
        return t
    }

    /// Server settings that make a model faster or smaller on this Mac. Values come from measurements on an
    /// M1 Pro with 32 GB (scripts/minitasks, scripts/bench.py); they only name settings of the oMLX server.
    static func tuning(for t: Traits, memoryGB: Int) -> [String: Any] {
        var s: [String: Any] = [:]
        if t.modelType == "qwen4_moe" {
            // The 20B n-gram table is a lookup read a few rows per token: left on disk it frees about 13 GB
            // for a few percent of speed. With less than 48 GB the model does not fit otherwise.
            if memoryGB < 48 { s["qwen4_ple_ssd_offload"] = true }
            // Drafting two tokens per step was the fastest setting on every kind of output (prose 45, code 54 tok/s
            // against 40 without); the server's adaptive default was slower than no drafting on prose.
            if t.hasMTP { s["mtp_enabled"] = true; s["mtp_fixed_depth"] = 2 }
        }
        if t.modelType.hasPrefix("inkling2") {
            // Drafting does not pay for Inkling 2 Mini on this class of Mac: 25.5 tok/s without it on prose and
            // code, 19.6 to 24.8 with it at any depth (only JSON gained, 8% at depth 1).
            s["mtp_enabled"] = false
        }
        return s
    }

    /// Settings the server holds for a model (its model_settings.json; empty when it has none yet).
    static func storedSettings(_ id: String) -> [String: Any] {
        guard let data = try? Data(contentsOf: dataDirectory.appendingPathComponent("model_settings.json")),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let models = root["models"] as? [String: Any] else { return [:] }
        return models[id] as? [String: Any] ?? [:]
    }

    /// Applies the tuning for a model, and the user's decision about its code. Returns true when something changed.
    /// Settings take effect the next time the server loads the model.
    @discardableResult
    func applyTuning(_ id: String, trustCode: Bool) async -> Bool {
        guard let t = Self.traits(of: id) else { return false }
        var want = Self.tuning(for: t, memoryGB: Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824))
        if t.shipsCode { want["trust_remote_code"] = trustCode }
        let have = Self.storedSettings(id)
        let changes = want.filter { key, value in
            guard let current = have[key] else { return true }
            return !(current as AnyObject).isEqual(value)
        }
        guard !changes.isEmpty else { return false }
        return (try? await json(request("/admin/api/models/\(Self.path(id))/settings", method: "PUT", body: changes, timeout: 20))) != nil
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
