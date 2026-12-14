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
            let state = await OllamaServer.shared.ensureRunning()
            serverState = state
            if case .running = state { await refresh() }
            else if !OpenAIClient.baseURL.isEmpty { await refresh() }
        }
        bootstrapTask = t
        await t.value
        bootstrapTask = nil
    }

    /// Models of the OpenAI-compatible server set in Settings, as "openai://<id>" entries.
    private func remoteModels() async -> [OllamaModel] {
        guard !OpenAIClient.baseURL.isEmpty, let ids = try? await OpenAIClient.shared.models() else { return [] }
        return ids.map { OllamaModel(name: OpenAIClient.prefix + $0, size: 0, family: "OpenAI-compatible server",
                                     parameterSize: "", quantization: "", contextLength: nil, modifiedAt: nil) }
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
            for m in remote { detailsByName[m.name] = Self.remoteDetails }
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
            for m in remote { detailsByName[m.name] = Self.remoteDetails }
            if remote.isEmpty { lastError = error.localizedDescription }
        }
    }

    func refreshRunning() async {
        let snapshot = SystemMemory.snapshot()
        if snapshot != memory { memory = snapshot }
        if let r = try? await client.runningModels() { running = corrected(r) }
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
        if OpenAIClient.isRemote(model) { return Self.remoteDetails }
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
        let n = Self.normalized(tag)
        return installed.contains { Self.normalized($0.name) == n }
    }

    // MARK: Pull

    func startPull(_ tag: String) {
        let tag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty, pulls[tag]?.isActive != true else { return }
        pullTasks[tag]?.cancel()
        pulls[tag] = PullState(status: "Starting…")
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

    func cancelPull(_ tag: String) {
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
        guard !OpenAIClient.isRemote(name) else { return }
        do { try await client.unload(model: name) }
        catch { lastError = "Could not unload \(name): \(error.localizedDescription)" }
        await refreshRunning()
    }
}
