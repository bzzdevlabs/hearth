import Foundation
import Observation

struct PluginError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A marketplace added with `Hearth plugin marketplace add`.
struct KnownMarketplace: Codable, Equatable, Identifiable {
    var name: String
    /// "directory" (used in place), "github" or "git" (a shallow clone under `marketplaces/`).
    var kind: String
    /// The folder, `owner/repo` or the git URL, as given.
    var source: String
    var ref: String?
    /// Where its marketplace.json is read from.
    var installLocation: String
    var id: String { name }
}

struct InstalledPlugin: Codable, Equatable, Identifiable {
    var name: String
    var marketplace: String
    var version: String
    /// The installed copy under `cache/`.
    var installPath: String
    var enabled: Bool
    var id: String { "\(name)@\(marketplace)" }
}

/// Marketplaces and plugins in the same formats as Claude Code, kept under `<support folder>/plugins/`:
///
///     known_marketplaces.json      installed_plugins.json
///     marketplaces/<name>/         clones (a marketplace added from a folder is read in place)
///     cache/<marketplace>/<plugin>/<version>/   installed copies
///     data/<plugin>@<marketplace>/              a folder each plugin may keep its own files in
///
/// Installing happens on the command line (see `PluginCLI`); the app reads what is there. Start here to use
/// plugins: `enabledMCPServers` is what a client for MCP servers needs.
@MainActor
@Observable
final class PluginStore {
    static let shared = PluginStore()

    var marketplaces: [KnownMarketplace] = []
    var installed: [InstalledPlugin] = []
    /// Bumped on every reload so views refresh.
    private(set) var version = 0
    @ObservationIgnored private var parsed: [String: PluginComponents] = [:]

    static var root: URL { AppSettings.supportDirectory.appendingPathComponent("plugins", isDirectory: true) }
    static var marketplacesDirectory: URL { root.appendingPathComponent("marketplaces", isDirectory: true) }
    static var cacheDirectory: URL { root.appendingPathComponent("cache", isDirectory: true) }
    static func dataDirectory(for id: String) -> URL { root.appendingPathComponent("data/\(id)", isDirectory: true) }
    private static var marketplacesFile: URL { root.appendingPathComponent("known_marketplaces.json") }
    private static var installedFile: URL { root.appendingPathComponent("installed_plugins.json") }

    private struct InstalledFile: Codable {
        var version = 1
        var plugins: [String: InstalledPlugin] = [:]
    }

    private init() { reload() }

    // MARK: Files

    /// Read both files again (the command line may have changed them). Missing or damaged files mean "nothing".
    func reload() {
        let dec = JSONDecoder()
        let known = (try? Data(contentsOf: Self.marketplacesFile)).flatMap { try? dec.decode([String: KnownMarketplace].self, from: $0) } ?? [:]
        marketplaces = known.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let file = (try? Data(contentsOf: Self.installedFile)).flatMap { try? dec.decode(InstalledFile.self, from: $0) }
        installed = (file?.plugins.values).map { Array($0) }?.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending } ?? []
        parsed = [:]
        version += 1
        // A plugin disabled or uninstalled from the command line meanwhile: its MCP servers stop now.
        MCPManager.shared.keepOnly(enabledMCPServers)
    }

    func save() throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: Self.root, withIntermediateDirectories: true)
        try enc.encode(Dictionary(uniqueKeysWithValues: marketplaces.map { ($0.name, $0) })).write(to: Self.marketplacesFile, options: .atomic)
        try enc.encode(InstalledFile(plugins: Dictionary(uniqueKeysWithValues: installed.map { ($0.id, $0) }))).write(to: Self.installedFile, options: .atomic)
        parsed = [:]
        version += 1
        MCPManager.shared.keepOnly(enabledMCPServers)
    }

    // MARK: Reading

    func marketplace(named name: String) -> KnownMarketplace? { marketplaces.first { $0.name == name } }

    func manifest(of m: KnownMarketplace) -> Result<MarketplaceManifest, PluginError> {
        PluginFormat.readMarketplace(at: URL(fileURLWithPath: m.installLocation, isDirectory: true))
    }

    /// What an installed plugin provides, read from its installed copy (kept until the next reload).
    func components(of p: InstalledPlugin) -> PluginComponents {
        if let c = parsed[p.id] { return c }
        let root = URL(fileURLWithPath: p.installPath, isDirectory: true)
        var c = PluginFormat.loadComponents(pluginID: p.id, root: root, installRoot: root, dataDir: Self.dataDirectory(for: p.id),
                                            entry: entry(of: p))
        for i in c.mcpServers.indices { c.mcpServers[i].plugin = p.id }
        parsed[p.id] = c
        return c
    }

    /// The marketplace's entry for a plugin, when the marketplace is still there: it may add components or turn `strict` off.
    private func entry(of p: InstalledPlugin) -> MarketplaceEntry? {
        guard let m = marketplace(named: p.marketplace), case .success(let manifest) = manifest(of: m) else { return nil }
        return manifest.entries.first { $0.name == p.name }
    }

    /// Finds an installed plugin by `name` or `name@marketplace`.
    func find(_ spec: String) throws -> InstalledPlugin {
        let matches = installed.filter { spec.contains("@") ? $0.id == spec : $0.name == spec }
        switch matches.count {
        case 1: return matches[0]
        case 0: throw PluginError("\(spec) is not installed.")
        default: throw PluginError("\(spec) is installed from several marketplaces (\(matches.map(\.id).joined(separator: ", "))): give name@marketplace.")
        }
    }

    // MARK: What the app uses

    var enabledPlugins: [InstalledPlugin] { installed.filter(\.enabled) }

    /// Sorted `name@marketplace` of the enabled plugins (the --report file lists them).
    var enabledIDs: [String] { enabledPlugins.map(\.id).sorted() }

    /// Every MCP server of every enabled plugin, variables expanded. The MCP client starts from here.
    var enabledMCPServers: [PluginMCPServer] { enabledPlugins.flatMap { components(of: $0).mcpServers } }

    /// The skills of enabled plugins, by their `<plugin>:<skill>` name.
    var enabledSkills: [(name: String, plugin: InstalledPlugin, skill: PluginSkill)] {
        enabledPlugins.flatMap { p in components(of: p).skills.map { ("\(p.name):\($0.name)", p, $0) } }
    }

    var hasSkills: Bool { enabledPlugins.contains { !components(of: $0).skills.isEmpty } }

    static let maxListedSkills = 30
    static let maxSkillDescription = 200

    /// The skills the model may use, listed for the end of the system prompt; empty without any.
    func skillPromptSection() -> String {
        let listed = enabledSkills.filter(\.skill.modelInvocable).prefix(Self.maxListedSkills)
        guard !listed.isEmpty else { return "" }
        let lines = listed.map { item -> String in
            let d = MemoryStore.oneLine(item.skill.description)
            return "- \(item.name): " + (d.count > Self.maxSkillDescription ? String(d.prefix(Self.maxSkillDescription - 1)) + "…" : d)
        }
        return "\n\n# Plugin skills\nWritten procedures from installed plugins. When one fits the request, read it with read_skill before starting:\n" + lines.joined(separator: "\n")
    }

    /// The text of a skill for `read_skill`: its body with the folder variables replaced, then the other files of the folder.
    func skillText(_ wanted: String) throws -> String {
        let name = wanted.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = enabledSkills
        let hit = all.first { $0.name == name } ?? { () -> (name: String, plugin: InstalledPlugin, skill: PluginSkill)? in
            let bare = all.filter { $0.skill.name == name }
            return bare.count == 1 ? bare[0] : nil
        }()
        guard let hit else {
            throw PluginError("No skill named “\(name)”. Available: \(all.map(\.name).joined(separator: ", ")).")
        }
        guard let raw = try? String(contentsOfFile: hit.skill.path, encoding: .utf8) else { throw PluginError("The skill file cannot be read.") }
        var body = Frontmatter.parse(raw).body
        for (key, value) in ["CLAUDE_SKILL_DIR": hit.skill.directory, "CLAUDE_PLUGIN_ROOT": hit.plugin.installPath,
                             "CLAUDE_PLUGIN_DATA": Self.dataDirectory(for: hit.plugin.id).path] {
            body = body.replacingOccurrences(of: "${\(key)}", with: value)
        }
        if body.count > 20_000 { body = String(body.prefix(20_000)) + "\n… [cut: the skill is longer than 20000 characters; open the file for the rest]" }
        let dir = URL(fileURLWithPath: hit.skill.directory)
        let files = (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])?.allObjects as? [URL] ?? [])
            .filter { $0.lastPathComponent != "SKILL.md" && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
            .map(\.path).sorted()
        var out = "# \(hit.name)\n\(body)"
        if !files.isEmpty { out += "\n\nOther files in this skill's folder (open them with your file tools):\n" + files.prefix(40).map { "- \($0)" }.joined(separator: "\n") }
        return out
    }

    // MARK: Slash commands

    /// What the model should be given for a message that starts with `/<plugin>:<command>` (or `/<command>` when
    /// only one enabled plugin has it); nil for any other message, which is sent as typed.
    func expandCommand(_ message: String) -> String? {
        guard message.hasPrefix("/") else { return nil }
        let token = message.dropFirst().prefix { !$0.isWhitespace }
        guard !token.isEmpty else { return nil }
        let arguments = message.dropFirst(1 + token.count).trimmingCharacters(in: .whitespacesAndNewlines)
        let all = enabledPlugins.flatMap { p in components(of: p).commands.map { (full: "\(p.name):\($0.name)", plugin: p, command: $0) } }
        let hit = all.first { $0.full == token } ?? { () -> (full: String, plugin: InstalledPlugin, command: PluginCommand)? in
            let bare = all.filter { $0.command.name == token }
            return bare.count == 1 ? bare[0] : nil
        }()
        guard let hit else { return nil }
        var body = hit.command.body.replacingOccurrences(of: "${CLAUDE_PLUGIN_ROOT}", with: hit.plugin.installPath)
        if body.contains("$ARGUMENTS") {
            body = body.replacingOccurrences(of: "$ARGUMENTS", with: arguments)
        } else if !arguments.isEmpty {
            body += "\n\nARGUMENTS: " + arguments
        }
        return "[Command /\(hit.full), from the \(hit.plugin.name) plugin. Do what it says.]\n\n" + body
    }
}
