import Foundation
import Observation

// MARK: - Pull state

struct PullState: Equatable {
    var status: String = ""          // latest status line from Ollama
    var completed: Int64 = 0         // bytes, summed over layers
    var total: Int64 = 0             // bytes, summed over layers seen so far
    var bytesPerSecond: Double = 0   // smoothed
    var error: String?
    var isActive: Bool = true

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(completed) / Double(total)))
    }
}

/// Aggregates Ollama's per-layer pull lines into one progress figure with a smoothed speed.
/// Pure value type with an injectable clock so it can be tested without a server.
struct PullTracker {
    private(set) var status = ""
    private(set) var bytesPerSecond: Double = 0
    private(set) var sawSuccess = false
    private var layers: [String: (total: Int64, completed: Int64)] = [:]
    private var lastSampleTime: TimeInterval?
    private var lastSampleBytes: Int64 = 0

    static let sampleInterval: TimeInterval = 0.5
    static let smoothing = 0.3

    var total: Int64 { layers.values.reduce(0) { $0 + $1.total } }
    var completed: Int64 { layers.values.reduce(0) { $0 + $1.completed } }

    mutating func ingest(_ p: PullProgress, now: TimeInterval) {
        if !p.status.isEmpty { status = p.status }
        if p.status == "success" { sawSuccess = true }
        if let digest = p.digest {
            var layer = layers[digest] ?? (0, 0)
            if let t = p.total { layer.total = t }
            if let c = p.completed { layer.completed = c }   // may be missing early: keep previous
            layers[digest] = layer
        }
        sample(now: now)
    }

    private mutating func sample(now: TimeInterval) {
        let bytes = completed
        guard let last = lastSampleTime else {
            lastSampleTime = now
            lastSampleBytes = bytes
            return
        }
        let dt = now - last
        guard dt >= Self.sampleInterval else { return }
        let instant = Double(max(0, bytes - lastSampleBytes)) / dt
        bytesPerSecond = bytesPerSecond == 0 ? instant : bytesPerSecond * (1 - Self.smoothing) + instant * Self.smoothing
        lastSampleTime = now
        lastSampleBytes = bytes
    }

    func snapshot(isActive: Bool = true, error: String? = nil) -> PullState {
        PullState(status: status, completed: completed, total: total,
                  bytesPerSecond: bytesPerSecond, error: error, isActive: isActive)
    }
}

// MARK: - Store

@MainActor @Observable final class ModelStore {
    static let shared = ModelStore()

    var serverState: OllamaServer.State?          // nil while starting
    /// The built-in MLX server: nil while starting or when it is not used.
    var mlxState: OMLXServer.State?
    var mlxModels: [MLXModel] = []
    /// Whether the MLX server runs with its native kernels (nil = unknown).
    var mlxKernels: Bool?
    /// MLX models that ship their own Python code and that the user has not yet allowed to run it: they cannot load.
    var mlxNeedsTrust: Set<String> = []
    @ObservationIgnored private var tunedMLX: Set<String> = []
    @ObservationIgnored private var mlxTasks: [String: String] = [:]     // pull tag -> download task id
    var installed: [OllamaModel] = []
    var running: [RunningModel] = []
    /// System memory state, refreshed with `running`.
    var memory = MemorySnapshot()
    var detailsByName: [String: ModelDetails] = [:]
    var pulls: [String: PullState] = [:]
    var lastError: String?

    @ObservationIgnored private var pullTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var bootstrapTask: Task<Void, Never>?
    @ObservationIgnored private let client = OllamaClient.shared

    init() {}

    // MARK: Lifecycle

    func bootstrap() async {
        if let t = bootstrapTask { await t.value; return }
        let t = Task { @MainActor in
            serverState = nil
            async let mlx: Void = startMLX()
            let state = await OllamaServer.shared.ensureRunning()
            serverState = state
            await mlx
            await refresh()
            Task { await self.warm() }
        }
        bootstrapTask = t
        await t.value
        bootstrapTask = nil
    }

    // MARK: Built-in MLX server

    /// Starts the MLX server when oMLX is installed and there is something for it to serve
    /// (a model folder, or the default model is an MLX one that may still have to be downloaded).
    func startMLX(force: Bool = false) async {
        guard OMLXServer.isInstalled else { mlxState = .missing; return }
        guard force || OMLXServer.hasModels || OMLXServer.isMLX(AppSettings.shared.v.defaultModel) else { mlxState = .stopped; return }
        if mlxState != .running { mlxState = nil }
        mlxState = await OMLXServer.shared.ensureRunning()
        if mlxState == .running { mlxKernels = await OMLXServer.shared.nativeKernels() }
    }

    /// Loads the default model and the helper model ahead of the first message and keeps them loaded,
    /// so that neither has to be loaded (or swapped for the other) in the middle of a task.
    func warm() async {
        let s = AppSettings.shared
        guard s.v.keepLoaded else { return }
        let main = s.v.defaultModel
        if OMLXServer.isMLX(main), mlxState == .running, isInstalled(main) {
            let id = OpenAIClient.modelID(main)
            try? await OMLXServer.shared.setPinned(id, true)
            if mlxModels.first(where: { $0.id == id })?.loaded != true { try? await OMLXServer.shared.load(id) }
        }
        let helper = s.v.utilityModel
        // A helper on the MLX server is loaded next to the main model, so the first title or page digest
        // does not wait for it (4 to 10 s) while the main model is answering.
        if OMLXServer.isMLX(helper), helper != main, mlxState == .running, isInstalled(helper) {
            let id = OpenAIClient.modelID(helper)
            try? await OMLXServer.shared.setPinned(id, true)
            if mlxModels.first(where: { $0.id == id })?.loaded != true { try? await OMLXServer.shared.load(id) }
        }
        if !helper.isEmpty, helper != main, !OpenAIClient.isRemote(helper), isInstalled(helper),
           !running.contains(where: { Self.normalized($0.name) == Self.normalized(helper) }) {
            let details = await self.details(for: helper)
            try? await client.load(model: helper, numCtx: s.numCtx(for: helper, details: details), keepAlive: -1)
        }
        await refreshRunning()
    }

    /// Gives each MLX model its server settings once per launch (see OMLXServer.tuning) and notes which ones wait
    /// for the user's permission to run the code they ship.
    private func tuneMLX(_ ids: [String]) async {
        let trusted = Set(AppSettings.shared.v.mlxTrustedCode)
        var waiting: Set<String> = []
        for id in ids {
            if OMLXServer.traits(of: id)?.shipsCode == true, !trusted.contains(id) { waiting.insert(id) }
            guard !tunedMLX.contains(id) else { continue }
            tunedMLX.insert(id)
            await OMLXServer.shared.applyTuning(id, trustCode: trusted.contains(id))
        }
        if waiting != mlxNeedsTrust { mlxNeedsTrust = waiting }
    }

    /// Records that the user allows an MLX model to run the Python code in its folder, and tells the server.
    func trustMLXCode(_ name: String) async {
        let id = OpenAIClient.modelID(name)
        if !AppSettings.shared.v.mlxTrustedCode.contains(id) { AppSettings.shared.v.mlxTrustedCode.append(id) }
        await OMLXServer.shared.applyTuning(id, trustCode: true)
        mlxNeedsTrust.remove(id)
        await refresh()
    }

    /// Models of the built-in MLX server ("mlx://<id>") and of the other server set in Settings ("openai://<id>").
    private func remoteModels() async -> [OllamaModel] {
        var out: [OllamaModel] = []
        if mlxState == .running, let list = try? await OMLXServer.shared.models() {
            mlxModels = list
            await tuneMLX(list.map(\.id))
            out += list.map { OllamaModel(name: OMLXServer.name($0.id), size: $0.estimatedBytes, family: "MLX",
                                          parameterSize: "", quantization: "MLX", contextLength: $0.contextLength, modifiedAt: nil) }
        } else {
            mlxModels = []
        }
        if !OpenAIClient.baseURL.isEmpty, let ids = try? await OpenAIClient.shared.models() {
            out += ids.map { OllamaModel(name: OpenAIClient.prefix + $0, size: 0, family: "OpenAI-compatible server",
                                         parameterSize: "", quantization: "", contextLength: nil, modifiedAt: nil) }
        }
        out += await mistralEntries()   // none while offline or without a key
        return out
    }

    /// What Hearth knows about a model that is not served by Ollama.
    private func remoteDetails(_ name: String) -> ModelDetails {
        if MistralClient.isMistral(name) { return mistralDetails(name) }
        guard OMLXServer.isMLX(name) else { return Self.remoteDetails }
        let m = mlxModels.first { OMLXServer.name($0.id) == name }
        var caps: Set<String> = ["completion", "tools", "thinking"]
        if m?.vision ?? false { caps.insert("vision") }
        // Inkling 2 cannot switch its reasoning off: asked for none, it reasoned longer than at "low" (seven
        // minutes before acting, measured). Without "none" in the list, Off maps to the lowest level it has.
        let alwaysReasons = OMLXServer.traits(of: OpenAIClient.modelID(name))?.modelType.hasPrefix("inkling2") ?? false
        let levels: [JSONValue] = (alwaysReasons ? [] : [.string("none")]) + [.string("low"), .string("medium"), .string("high")]
        return ModelDetails(capabilities: caps, contextLength: m?.contextLength, thinkingValues: levels,
                            quantization: "MLX", family: "MLX")
    }

    /// What Hearth assumes about a model it cannot ask the server about.
    static let remoteDetails = ModelDetails(capabilities: ["completion", "tools", "thinking", "vision"], contextLength: nil,
                                            thinkingValues: [.string("low"), .string("medium"), .string("high")])

    func refresh() async {
        let remote = await remoteModels()
        do {
            let models = try await client.installedModels()
            installed = models + remote
            let names = Set(models.map(\.name))
            detailsByName = detailsByName.filter { names.contains($0.key) }
            for m in remote { detailsByName[m.name] = remoteDetails(m.name) }
            await refreshRunning()
            let client = self.client
            let fetched = await withTaskGroup(of: (String, ModelDetails?).self) { group in
                for n in names { group.addTask { (n, try? await client.details(of: n)) } }
                var out: [String: ModelDetails] = [:]
                for await (n, d) in group { if let d { out[n] = d } }
                return out
            }
            for (n, d) in fetched where names.contains(n) { detailsByName[n] = d }
        } catch {
            installed = remote
            for m in remote { detailsByName[m.name] = remoteDetails(m.name) }
            await refreshRunning()
            if remote.isEmpty { lastError = error.localizedDescription }
        }
    }

    func refreshRunning() async {
        let snapshot = SystemMemory.snapshot()
        if snapshot != memory { memory = snapshot }
        var list = (try? await client.runningModels()).map(corrected) ?? []
        if mlxState == .running, let models = try? await OMLXServer.shared.models() {
            mlxModels = models
            let ctx = AppSettings.shared.v.defaultNumCtx
            list += models.filter { $0.loaded || $0.loading }.map {
                let bytes = $0.loadedBytes > 0 ? $0.loadedBytes : $0.estimatedBytes
                return RunningModel(name: OMLXServer.name($0.id), size: bytes, sizeVRAM: bytes, contextLength: ctx, expiresAt: nil)
            }
        }
        if list != running { running = list }
    }

    /// Newer Ollama runners memory-map the weights and report only the rest
    /// (context cache, buffers) as the loaded size. Add the weights back so the
    /// figure shown is what the model really holds in memory.
    private func corrected(_ list: [RunningModel]) -> [RunningModel] {
        // One model loaded: the runner's real memory is known exactly.
        if list.count == 1, var only = list.first, memory.runnerBytes > 0 {
            let real = max(only.size, memory.runnerBytes)
            only.sizeVRAM = only.sizeVRAM >= only.size ? real : only.sizeVRAM
            only.size = real
            return [only]
        }
        return list.map { m in
            let n = Self.normalized(m.name)
            guard let file = installed.first(where: { Self.normalized($0.name) == n })?.size,
                  m.size < file else { return m }
            var c = m
            c.size = m.size + file
            c.sizeVRAM = m.sizeVRAM + file
            return c
        }
    }

    func details(for model: String) async -> ModelDetails? {
        if OpenAIClient.isRemote(model) { return detailsByName[model] ?? remoteDetails(model) }
        if let d = detailsByName[model] { return d }
        guard let d = try? await client.details(of: model) else { return nil }
        detailsByName[model] = d
        return d
    }

    private static func normalized(_ tag: String) -> String {
        let t = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = t.split(separator: "/").last.map(String.init) ?? t
        return last.contains(":") ? t : t + ":latest"
    }

    func isInstalled(_ tag: String) -> Bool {
        if MistralClient.isMistral(tag), AppSettings.shared.v.offline { return false }
        let n = Self.normalized(tag)
        return installed.contains { Self.normalized($0.name) == n }
    }

    // MARK: Pull

    func startPull(_ tag: String) {
        if AppSettings.shared.v.offline {
            pulls[tag] = PullState(status: "", error: "Offline mode is on (Settings): downloads are disabled.", isActive: false)
            return
        }
        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty, pulls[tag]?.isActive != true else { return }
        pullTasks[tag]?.cancel()
        pulls[tag] = PullState(status: "Starting…")
        if let repo = Self.mlxRepo(for: tag) {
            guard OMLXServer.canChangeModels else {
                pulls[tag] = PullState(status: "", error: "The MLX models on this Mac are shared (\(OMLXServer.modelDirectory.path)) and managed by another account: ask that account to download this one.", isActive: false)
                return
            }
            startMLXPull(tag, repo: repo); return
        }
        let client = self.client
        pullTasks[tag] = Task { @MainActor [weak self] in
            var tracker = PullTracker()
            var lastPublish = -Double.infinity
            let clock = { ProcessInfo.processInfo.systemUptime }
            do {
                for try await p in client.pull(model: tag) {
                    guard let self, !Task.isCancelled else { return }
                    let now = clock()
                    tracker.ingest(p, now: now)
                    if now - lastPublish >= 0.25 {
                        lastPublish = now
                        self.pulls[tag] = tracker.snapshot()
                    }
                }
                guard let self, !Task.isCancelled else { return }
                if tracker.sawSuccess {
                    self.pulls[tag] = nil
                    self.pullTasks[tag] = nil
                    await self.refresh()
                } else {
                    self.pulls[tag] = tracker.snapshot(isActive: false, error: "The download ended before Ollama reported success. Try again to resume.")
                    self.pullTasks[tag] = nil
                }
            } catch {
                guard let self, !Task.isCancelled, !(error is CancellationError) else { return }
                if (error as? URLError)?.code == .cancelled { return }
                self.pulls[tag] = tracker.snapshot(isActive: false, error: error.localizedDescription)
                self.pullTasks[tag] = nil
            }
        }
    }

    /// Hugging Face repository behind a pull request for the MLX server: a catalog entry, or a typed
    /// "mlx://org/repo" or "hf:org/repo".
    static func mlxRepo(for tag: String) -> String? {
        if let repo = ModelCatalog.entries.first(where: { $0.tag == tag })?.repo { return repo }
        for p in [OMLXServer.prefix, "hf:"] where tag.hasPrefix(p) {
            let rest = String(tag.dropFirst(p.count))
            if rest.split(separator: "/").count == 2 { return rest }
        }
        return nil
    }

    /// Download through the MLX server's own Hugging Face downloader, polling its task for progress.
    private func startMLXPull(_ tag: String, repo: String) {
        pullTasks[tag] = Task { @MainActor [weak self] in
            guard let self else { return }
            @MainActor func fail(_ message: String) {
                self.pulls[tag] = PullState(status: "", error: message, isActive: false)
                self.pullTasks[tag] = nil
                self.mlxTasks[tag] = nil
            }
            await self.startMLX(force: true)
            guard self.mlxState == .running else {
                return fail(self.mlxState == .missing
                    ? "This model runs on oMLX, which is not installed. In Terminal: brew install jundot/omlx/omlx"
                    : "The MLX server could not be started.")
            }
            let taskID: String
            do { taskID = try await OMLXServer.shared.startDownload(repo: repo) }
            catch { return fail(error.localizedDescription) }
            self.mlxTasks[tag] = taskID
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 700_000_000)
                guard !Task.isCancelled else { return }
                guard let t = (try? await OMLXServer.shared.downloads())?.first(where: { $0.taskID == taskID }) else { continue }
                switch t.status {
                case "completed":
                    self.pulls[tag] = nil
                    self.pullTasks[tag] = nil
                    self.mlxTasks[tag] = nil
                    await self.refresh()
                    return
                case "failed", "cancelled":
                    return fail(t.error ?? "The download was \(t.status).")
                default:
                    self.pulls[tag] = PullState(status: t.status == "downloading" ? "pulling" : t.status,
                                                completed: t.downloaded, total: t.total, bytesPerSecond: t.bytesPerSecond)
                }
            }
        }
    }

    func cancelPull(_ tag: String) {
        if let id = mlxTasks[tag] {
            mlxTasks[tag] = nil
            Task { await OMLXServer.shared.cancelDownload(id) }
        }
        pullTasks[tag]?.cancel()
        pullTasks[tag] = nil
        pulls[tag] = nil
    }

    /// Hide a failed pull's error row.
    func dismissPull(_ tag: String) {
        guard pulls[tag]?.isActive != true else { return }
        pulls[tag] = nil
    }

    // MARK: Delete / unload

    func delete(_ name: String) async {
        if OMLXServer.isMLX(name) {
            guard OMLXServer.canChangeModels else {
                lastError = "The MLX models on this Mac are shared and managed by another account: \(OpenAIClient.modelID(name)) can only be removed from that account."
                return
            }
            do { try await OMLXServer.shared.delete(OpenAIClient.modelID(name)) }
            catch { lastError = "Could not delete \(OpenAIClient.modelID(name)): \(error.localizedDescription)" }
            detailsByName[name] = nil
            await refresh()
            return
        }
        guard !OpenAIClient.isRemote(name) else {
            lastError = "\(OpenAIClient.modelID(name)) belongs to the other model server; remove it there."
            return
        }
        do {
            try await client.delete(model: name)
            detailsByName[name] = nil
        } catch {
            lastError = "Could not delete \(name): \(error.localizedDescription)"
        }
        await refresh()
    }

    func unload(_ name: String) async {
        if OMLXServer.isMLX(name) {
            do { try await OMLXServer.shared.unload(OpenAIClient.modelID(name)) }
            catch { lastError = "Could not unload \(OpenAIClient.modelID(name)): \(error.localizedDescription)" }
            await refreshRunning()
            return
        }
        guard !OpenAIClient.isRemote(name) else { return }
        do { try await client.unload(model: name) }
        catch { lastError = "Could not unload \(name): \(error.localizedDescription)" }
        await refreshRunning()
    }
}
