import Foundation
import Observation

/// Per-model overrides. Lets a small or untested model be held to a lower autonomy than the session asks for.
struct ModelProfile: Codable, Hashable {
    var numCtx: Int?
    var maxPermission: PermissionMode?
    var defaultEffort: Effort?
}

struct SettingsData: Codable, Equatable {
    var defaultModel = ""
    /// Model for session titles. Empty = the session's own model.
    var utilityModel = ""
    /// Model for subagents. Empty = the session's own model.
    var subagentModel = ""
    var defaultEffort: Effort = .low
    var defaultPermission: PermissionMode = .ask
    var defaultNumCtx = 32768
    var defaultWorkingDirectory = ""
    var maxSteps = 40
    /// Minutes a model stays in memory after its last use. 0 = unload right after each reply.
    var keepAliveMinutes = 10
    /// Key of Hearth's own MLX server, generated on first launch.
    var mlxKey = ""
    /// Upper limit of the MLX server's on-disk prompt cache.
    var mlxCacheGB = 4
    /// How much memory the MLX server leaves to other apps: "safe", "balanced" or "aggressive" (oMLX's memory guard).
    var mlxMemoryGuard = "balanced"
    /// MLX models whose own Python code (tokenizer, chat format) the user allowed to run.
    var mlxTrustedCode: [String] = []
    /// Keep the default model and the helper model in memory while Hearth is open.
    var keepLoaded = true
    /// Let the helper model read web pages and hand the session's model a short digest.
    var digestWeb = true
    /// Optional second model server speaking the OpenAI API (oMLX, LM Studio, llama.cpp server). Empty = none.
    var openAIBaseURL = ""
    var openAIKey = ""
    var toolRules: [String: ToolRule] = [:]
    var modelProfiles: [String: ModelProfile] = [:]
    var defaultGroups: [ToolGroup] = ToolGroup.allCases
    /// Look for a newer release once a day and offer to install it.
    var autoUpdateCheck = true
    /// Work without any network: no web tools, no downloads, no update check, and the model server is told not to
    /// contact anything. Everything else runs as usual.
    var offline = false
    /// When the model says it is done after changing files, run the project's build and tests and hand it any failure.
    var verifyBeforeFinish = true
    /// Let the model save lasting facts (global or per project) and list them in its prompt.
    var memoryEnabled = true
    /// Names the user gave models, by tag. Display only: the tag is what is stored and sent.
    var modelAliases: [String: String] = [:]
    /// Let paired browsers follow and steer sessions through the relay (docs/remote-control.md).
    var remoteEnabled = false
    /// The relay, for example https://hearth.example.org. Empty = none.
    var relayURL = ""

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = SettingsData()
        defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? d.defaultModel
        utilityModel = try c.decodeIfPresent(String.self, forKey: .utilityModel) ?? d.utilityModel
        subagentModel = try c.decodeIfPresent(String.self, forKey: .subagentModel) ?? d.subagentModel
        defaultEffort = try c.decodeIfPresent(Effort.self, forKey: .defaultEffort) ?? d.defaultEffort
        defaultPermission = try c.decodeIfPresent(PermissionMode.self, forKey: .defaultPermission) ?? d.defaultPermission
        defaultNumCtx = try c.decodeIfPresent(Int.self, forKey: .defaultNumCtx) ?? d.defaultNumCtx
        defaultWorkingDirectory = try c.decodeIfPresent(String.self, forKey: .defaultWorkingDirectory) ?? d.defaultWorkingDirectory
        maxSteps = try c.decodeIfPresent(Int.self, forKey: .maxSteps) ?? d.maxSteps
        keepAliveMinutes = try c.decodeIfPresent(Int.self, forKey: .keepAliveMinutes) ?? d.keepAliveMinutes
        mlxKey = try c.decodeIfPresent(String.self, forKey: .mlxKey) ?? d.mlxKey
        mlxCacheGB = try c.decodeIfPresent(Int.self, forKey: .mlxCacheGB) ?? d.mlxCacheGB
        mlxMemoryGuard = try c.decodeIfPresent(String.self, forKey: .mlxMemoryGuard) ?? d.mlxMemoryGuard
        mlxTrustedCode = try c.decodeIfPresent([String].self, forKey: .mlxTrustedCode) ?? d.mlxTrustedCode
        keepLoaded = try c.decodeIfPresent(Bool.self, forKey: .keepLoaded) ?? d.keepLoaded
        digestWeb = try c.decodeIfPresent(Bool.self, forKey: .digestWeb) ?? d.digestWeb
        openAIBaseURL = try c.decodeIfPresent(String.self, forKey: .openAIBaseURL) ?? d.openAIBaseURL
        openAIKey = try c.decodeIfPresent(String.self, forKey: .openAIKey) ?? d.openAIKey
        toolRules = try c.decodeIfPresent([String: ToolRule].self, forKey: .toolRules) ?? d.toolRules
        modelProfiles = try c.decodeIfPresent([String: ModelProfile].self, forKey: .modelProfiles) ?? d.modelProfiles
        defaultGroups = try c.decodeIfPresent([ToolGroup].self, forKey: .defaultGroups) ?? d.defaultGroups
        autoUpdateCheck = try c.decodeIfPresent(Bool.self, forKey: .autoUpdateCheck) ?? d.autoUpdateCheck
        offline = try c.decodeIfPresent(Bool.self, forKey: .offline) ?? d.offline
        verifyBeforeFinish = try c.decodeIfPresent(Bool.self, forKey: .verifyBeforeFinish) ?? d.verifyBeforeFinish
        memoryEnabled = try c.decodeIfPresent(Bool.self, forKey: .memoryEnabled) ?? d.memoryEnabled
        modelAliases = try c.decodeIfPresent([String: String].self, forKey: .modelAliases) ?? d.modelAliases
        remoteEnabled = try c.decodeIfPresent(Bool.self, forKey: .remoteEnabled) ?? d.remoteEnabled
        relayURL = try c.decodeIfPresent(String.self, forKey: .relayURL) ?? d.relayURL
    }
}

@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    var v: SettingsData { didSet { publish() } }

    /// Copies the settings the network clients read into their own (non-actor) storage.
    private func publish() {
        ChatRequest.defaultKeepAlive = "\(v.keepAliveMinutes)m"
        OpenAIClient.baseURL = openAIOverride ?? v.openAIBaseURL
        OpenAIClient.apiKey = v.openAIKey
        OMLXServer.apiKey = v.mlxKey
        OMLXServer.cacheGB = v.mlxCacheGB
        OMLXServer.memoryGuard = v.mlxMemoryGuard
        OMLXServer.offline = v.offline
        MistralClient.offline = v.offline
        ChatRequest.pinned = v.keepLoaded && !v.utilityModel.isEmpty ? [v.utilityModel] : []
    }
    /// Launch-argument override of the context length (testing only, never saved).
    @ObservationIgnored var ctxOverride: Int?
    /// Launch-argument override of the helper model used for web digests (testing only, never saved).
    @ObservationIgnored var helperOverride: String?
    /// Launch-argument override of the OpenAI-compatible server URL (testing only, never saved).
    @ObservationIgnored var openAIOverride: String? { didSet { publish() } }

    static let supportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        // --data-dir keeps a scripted run's settings and sessions apart from the user's own.
        let dir = Automation.value("--data-dir").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? base.appendingPathComponent("Hearth", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static var fileURL: URL { supportDirectory.appendingPathComponent("settings.json") }

    /// Settings a new account on this Mac starts from, written by whoever set the machine up (for example
    /// offline mode on). Read once, when the account has no settings of its own yet.
    static let sharedDefaultsURL = URL(fileURLWithPath: "/Users/Shared/Hearth/defaults.json")

    private init() {
        if let data = try? Data(contentsOf: Self.fileURL), let s = try? JSONDecoder().decode(SettingsData.self, from: data) {
            v = s
        } else if Automation.value("--data-dir") == nil, let data = try? Data(contentsOf: Self.sharedDefaultsURL),
                  var s = try? JSONDecoder().decode(SettingsData.self, from: data) {
            // What belongs to one person does not carry over: the server key, consent to run a model's code,
            // tool rules such as "always allow", a working folder inside someone else's home, and remote control.
            let own = SettingsData()
            s.mlxKey = own.mlxKey
            s.mlxTrustedCode = own.mlxTrustedCode
            s.toolRules = own.toolRules
            s.defaultWorkingDirectory = own.defaultWorkingDirectory
            s.remoteEnabled = own.remoteEnabled
            v = s
        } else {
            v = SettingsData()
        }
        if v.mlxKey.isEmpty {
            v.mlxKey = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
            save()
        }
        publish()
    }

    func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(v) { try? data.write(to: Self.fileURL, options: .atomic) }
    }

    /// Folder new sessions work in. Created on first use.
    var workingDirectory: URL {
        let path = v.defaultWorkingDirectory.isEmpty ? NSHomeDirectory() + "/Hearth" : (v.defaultWorkingDirectory as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: path, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Context length is per model (not per session): two sessions asking the same model for different
    /// context sizes would make Ollama reload it on every turn.
    func numCtx(for model: String, details: ModelDetails? = nil) -> Int {
        // A cloud model has its own fixed context; nothing is loaded here, so use all of it unless asked otherwise.
        if MistralClient.isMistral(model) {
            return ctxOverride ?? v.modelProfiles[model]?.numCtx ?? details?.contextLength ?? 32_768
        }
        let wanted = ctxOverride ?? v.modelProfiles[model]?.numCtx ?? v.defaultNumCtx
        if let limit = details?.contextLength, limit > 0 { return min(wanted, limit) }
        return wanted
    }

    func rule(for tool: String) -> ToolRule { v.toolRules[tool] ?? .followMode }

    /// The session's mode, capped by the model's maximum autonomy if one is set.
    func effectiveMode(_ mode: PermissionMode, model: String) -> PermissionMode {
        guard let cap = v.modelProfiles[model]?.maxPermission else { return mode }
        return min(mode, cap)
    }
}
