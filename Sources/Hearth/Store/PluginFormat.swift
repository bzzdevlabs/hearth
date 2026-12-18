import Foundation

// Reading Claude Code plugins and marketplaces from disk. Pure functions: no state, no side effects, so the
// command line, the app and (later) the MCP client all see a plugin the same way.

/// YAML front matter of a Markdown file: only `key: value` lines and folded or literal block text, which is
/// all that skills, commands and agents use. It is read only when `---` is the first line.
struct Frontmatter {
    var fields: [String: String] = [:]
    var body: String

    static func parse(_ text: String) -> Frontmatter {
        let lines = text.components(separatedBy: "\n")
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == "---",
              let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            return Frontmatter(body: text)
        }
        var fields: [String: String] = [:]
        var i = 1
        while i < end {
            let line = lines[i]
            i += 1
            guard let colon = line.firstIndex(of: ":"), !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            let key = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if let marker = value.first, ">|".contains(marker), value.dropFirst().allSatisfy({ "+-".contains($0) }) {
                var block: [String] = []
                while i < end, lines[i].hasPrefix(" ") || lines[i].hasPrefix("\t") || lines[i].isEmpty {
                    block.append(lines[i].trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                value = block.filter { !$0.isEmpty }.joined(separator: marker == ">" ? " " : "\n")
            } else if value.count >= 2, let q = value.first, q == "\"" || q == "'", value.last == q {
                value = String(value.dropFirst().dropLast())
            }
            if !key.isEmpty { fields[key] = value }
        }
        return Frontmatter(fields: fields, body: lines[(end + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func flag(_ key: String) -> Bool { fields[key]?.lowercased() == "true" }
}

// MARK: Components of one plugin

struct PluginSkill: Equatable {
    var name: String
    var description: String
    /// Absolute path of SKILL.md.
    var path: String
    /// False when the skill says `disable-model-invocation: true`: the model is not told about it.
    var modelInvocable: Bool
    var directory: String { (path as NSString).deletingLastPathComponent }
}

struct PluginCommand: Equatable {
    /// How it is typed after the plugin name: "shout", or "db:migrate" for commands/db/migrate.md.
    var name: String
    var description: String
    var argumentHint: String
    var body: String
}

struct PluginAgent: Equatable {
    var name: String
    var description: String
}

enum PluginMCPKind: String { case stdio, http, sse }

/// One MCP server a plugin declares, with every variable already expanded. Nothing in Hearth runs it yet.
struct PluginMCPServer: Equatable {
    /// "name@marketplace" of the plugin that declares it.
    var plugin: String
    var name: String
    var kind: PluginMCPKind
    var command: String
    var args: [String]
    var env: [String: String]
    var url: String
    var headers: [String: String]

    /// The command a stdio server would run, or the address of a remote one, for display.
    var commandLine: String {
        kind == .stdio ? ([command] + args).map(PluginFormat.shellQuote).joined(separator: " ") : "\(kind.rawValue) \(url)"
    }
}

struct PluginComponents: Equatable {
    var skills: [PluginSkill] = []
    var commands: [PluginCommand] = []
    var agents: [PluginAgent] = []
    /// Event names only: Hearth does not run hooks.
    var hooks: [String] = []
    var mcpServers: [PluginMCPServer] = []
}

// MARK: Marketplace manifest

/// Where a plugin comes from, as a marketplace entry says.
enum PluginSourceSpec: Equatable {
    case relative(String)
    case github(repo: String, ref: String?, sha: String?)
    case git(url: String, ref: String?, sha: String?)
    case gitSubdir(url: String, path: String, ref: String?, sha: String?)
    /// npm, archive, command or anything unknown: named so the message can say what it was.
    case unsupported(String)
}

struct MarketplaceEntry {
    var name: String
    var description: String
    var version: String?
    var strict: Bool
    var source: PluginSourceSpec
    /// The entry as written, for the components it may declare itself.
    var raw: [String: Any]
}

struct MarketplaceManifest {
    var name: String
    var description: String
    var entries: [MarketplaceEntry]
}

enum PluginFormat {
    static func readJSON(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Marketplace and plugin names: letters, digits, `.`, `_` and `-`.
    /// A version as a folder name: the manifest's text is not trusted to be one.
    static func folderName(forVersion v: String) -> String {
        let cleaned = String(v.unicodeScalars.map { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-+".unicodeScalars.contains($0)) ? Character($0) : "_" }.prefix(64))
        return isValidName(cleaned.replacingOccurrences(of: "+", with: "-")) ? cleaned : "unknown"
    }

    static func isValidName(_ s: String) -> Bool {
        // Names become folder names: nothing that could climb out of the plugin folders.
        !s.isEmpty && !s.hasPrefix(".") && !s.contains("..")
            && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
    }

    static func shellQuote(_ s: String) -> String {
        s.isEmpty || s.contains(where: { !($0.isLetter || $0.isNumber || "/._-=:@%+,".contains($0)) })
            ? "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" : s
    }

    // MARK: Marketplace

    static func readMarketplace(at dir: URL) -> Result<MarketplaceManifest, PluginError> {
        let file = dir.appendingPathComponent(".claude-plugin/marketplace.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            return .failure(PluginError("No .claude-plugin/marketplace.json in \(dir.path)."))
        }
        guard let json = readJSON(file) else { return .failure(PluginError("\(file.path) is not valid JSON.")) }
        guard let name = json["name"] as? String, isValidName(name) else {
            return .failure(PluginError("The marketplace needs a \"name\" of letters, digits, '.', '_' or '-'."))
        }
        let metadata = json["metadata"] as? [String: Any]
        let pluginRoot = (metadata?["pluginRoot"] as? String) ?? ""
        let entries: [MarketplaceEntry] = (json["plugins"] as? [Any] ?? []).compactMap { item in
            guard let e = item as? [String: Any], let n = e["name"] as? String, isValidName(n), let s = e["source"] else { return nil }
            return MarketplaceEntry(name: n, description: e["description"] as? String ?? "", version: e["version"] as? String,
                                    strict: e["strict"] as? Bool ?? true, source: sourceSpec(s, pluginRoot: pluginRoot), raw: e)
        }
        let description = json["description"] as? String ?? metadata?["description"] as? String ?? ""
        return .success(MarketplaceManifest(name: name, description: description, entries: entries))
    }

    private static func sourceSpec(_ s: Any, pluginRoot: String) -> PluginSourceSpec {
        if let path = s as? String {
            // A bare name is looked up under metadata.pluginRoot.
            if path.hasPrefix("./") || path.hasPrefix("../") || pluginRoot.isEmpty { return .relative(path) }
            return .relative(pluginRoot.hasSuffix("/") ? pluginRoot + path : pluginRoot + "/" + path)
        }
        guard let o = s as? [String: Any], let kind = o["source"] as? String else { return .unsupported("unknown") }
        let ref = o["ref"] as? String, sha = o["sha"] as? String
        switch kind {
        case "github":
            guard let repo = o["repo"] as? String else { return .unsupported("github without repo") }
            return .github(repo: repo, ref: ref, sha: sha)
        case "url":
            guard let url = o["url"] as? String else { return .unsupported("url without url") }
            return .git(url: url, ref: ref, sha: sha)
        case "git-subdir":
            guard let url = o["url"] as? String, let path = o["path"] as? String else { return .unsupported("git-subdir without url or path") }
            return .gitSubdir(url: url, path: path, ref: ref, sha: sha)
        default: return .unsupported(kind)
        }
    }

    // MARK: Plugin components

    /// Reads what a plugin at `root` provides. `installRoot` is where it lives (or will live) once installed:
    /// `${CLAUDE_PLUGIN_ROOT}` expands to it, so the command line shown before installing is the one that will run.
    static func loadComponents(pluginID: String, root: URL, installRoot: URL, dataDir: URL, entry: MarketplaceEntry?) -> PluginComponents {
        let root = root.standardizedFileURL
        let pluginJSON = readJSON(root.appendingPathComponent(".claude-plugin/plugin.json"))
        // strict (the default): plugin.json plus what the entry adds. Not strict: the entry is the whole definition.
        var manifests: [[String: Any]] = []
        if entry?.strict ?? true, let pluginJSON { manifests.append(pluginJSON) }
        if let raw = entry?.raw { manifests.append(raw) }
        func specs(_ key: String) -> [Any] {
            manifests.flatMap { m -> [Any] in
                guard let v = m[key] else { return [] }
                return (v as? [Any]) ?? [v]
            }
        }
        /// A path from a manifest, kept only when it stays inside the plugin.
        func inside(_ rel: String) -> URL? {
            let url = root.appendingPathComponent(rel).standardizedFileURL
            return url.path == root.path || url.path.hasPrefix(root.path + "/") ? url : nil
        }
        func paths(_ key: String) -> [URL] { specs(key).compactMap { ($0 as? String).flatMap(inside) } }
        let fm = FileManager.default
        func isDir(_ u: URL) -> Bool { var d: ObjCBool = false; return fm.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue }
        func markdownFiles(in dir: URL) -> [URL] {
            guard let walker = fm.enumerator(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
            return (walker.allObjects as? [URL] ?? []).filter { $0.pathExtension.lowercased() == "md" }
                .sorted { $0.path < $1.path }
        }

        var out = PluginComponents()

        // Skills: the default folder plus any listed; a listed path is a skill folder or a folder of them.
        var skillDirs: [URL] = []
        for base in [root.appendingPathComponent("skills")] + paths("skills") where isDir(base) {
            if fm.fileExists(atPath: base.appendingPathComponent("SKILL.md").path) { skillDirs.append(base); continue }
            let kids = (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
            skillDirs += kids.filter { isDir($0) && !$0.lastPathComponent.hasPrefix(".") }.sorted { $0.path < $1.path }
        }
        var seen = Set<String>()
        for dir in skillDirs where seen.insert(dir.path).inserted {
            let file = dir.appendingPathComponent("SKILL.md")
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let fm = Frontmatter.parse(text)
            var description = [fm.fields["description"], fm.fields["when_to_use"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
            if description.isEmpty { description = fm.body.split(separator: "\n").first { !$0.hasPrefix("#") && !$0.isEmpty }.map(String.init) ?? "" }
            out.skills.append(PluginSkill(name: fm.fields["name"].flatMap { $0.isEmpty ? nil : $0 } ?? dir.lastPathComponent,
                                          description: description, path: file.path, modelInvocable: !fm.flag("disable-model-invocation")))
        }

        // Commands and agents: a listed path replaces the default folder.
        func markdown(_ key: String, _ folder: String) -> [(url: URL, base: URL)] {
            let listed = paths(key)
            let bases = listed.isEmpty ? [root.appendingPathComponent(folder)] : listed
            return bases.flatMap { base -> [(URL, URL)] in
                isDir(base) ? markdownFiles(in: base).map { ($0, base) } : (fm.fileExists(atPath: base.path) ? [(base, base.deletingLastPathComponent())] : [])
            }
        }
        for (file, base) in markdown("commands", "commands") {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let parsed = Frontmatter.parse(text)
            let rel = String(file.standardizedFileURL.path.dropFirst(base.standardizedFileURL.path.count + 1))
            let name = (rel as NSString).deletingPathExtension.replacingOccurrences(of: "/", with: ":")
            let description = parsed.fields["description"] ?? parsed.body.split(separator: "\n").first.map { String($0.prefix(120)) } ?? ""
            out.commands.append(PluginCommand(name: name, description: description, argumentHint: parsed.fields["argument-hint"] ?? "", body: parsed.body))
        }
        for (file, _) in markdown("agents", "agents") {
            guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let parsed = Frontmatter.parse(text)
            out.agents.append(PluginAgent(name: parsed.fields["name"] ?? (file.lastPathComponent as NSString).deletingPathExtension,
                                          description: parsed.fields["description"] ?? ""))
        }

        // Hooks: the default file merged with listed files or inline tables. Only the event names are kept.
        var events = Set<String>()
        func collectEvents(_ json: [String: Any]) {
            let table = (json["hooks"] as? [String: Any]) ?? json
            events.formUnion(table.keys)
        }
        if let j = readJSON(root.appendingPathComponent("hooks/hooks.json")) { collectEvents(j) }
        for s in specs("hooks") {
            if let p = (s as? String).flatMap(inside), let j = readJSON(p) { collectEvents(j) }
            else if let o = s as? [String: Any] { collectEvents(o) }
        }
        out.hooks = events.sorted()

        // MCP servers: default .mcp.json merged with listed files or inline maps; a later one of the same name replaces.
        var configs: [String: [String: Any]] = [:]
        func collectServers(_ json: [String: Any]) {
            let map = (json["mcpServers"] as? [String: Any]) ?? json
            for (name, cfg) in map { if let c = cfg as? [String: Any] { configs[name] = c } }
        }
        if let j = readJSON(root.appendingPathComponent(".mcp.json")) { collectServers(j) }
        for s in specs("mcpServers") {
            if let p = (s as? String).flatMap(inside), let j = readJSON(p) { collectServers(j) }
            else if let o = s as? [String: Any] { collectServers(o) }
        }
        let vars = ["CLAUDE_PLUGIN_ROOT": installRoot.path, "CLAUDE_PLUGIN_DATA": dataDir.path]
        func x(_ v: Any?) -> String { expand(v as? String ?? "", vars: vars) }
        func xmap(_ v: Any?) -> [String: String] {
            (v as? [String: Any] ?? [:]).reduce(into: [:]) { $0[$1.key] = x($1.value) }
        }
        for name in configs.keys.sorted() {
            let c = configs[name]!
            let url = x(c["url"])
            let kind = (c["type"] as? String).flatMap(PluginMCPKind.init(rawValue:)) ?? (url.isEmpty ? .stdio : .http)
            out.mcpServers.append(PluginMCPServer(plugin: pluginID, name: name, kind: kind, command: x(c["command"]),
                                                  args: (c["args"] as? [Any] ?? []).map { x($0) }, env: xmap(c["env"]), url: url, headers: xmap(c["headers"])))
        }
        return out
    }

    /// `${VAR}` and `${VAR:-default}`: plugin variables first, then the environment; unset means the default, or empty.
    static func expand(_ s: String, vars: [String: String]) -> String {
        guard s.contains("${") else { return s }
        var out = ""
        var rest = Substring(s)
        while let open = rest.range(of: "${") {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].firstIndex(of: "}") else { out += rest[open.lowerBound...]; return out }
            let inner = String(rest[open.upperBound..<close])
            let parts = inner.components(separatedBy: ":-")
            let name = parts[0]
            let fallback = parts.count > 1 ? parts.dropFirst().joined(separator: ":-") : ""
            let value = vars[name] ?? ProcessInfo.processInfo.environment[name]
            out += (value?.isEmpty == false) ? value! : fallback
            rest = rest[rest.index(after: close)...]
        }
        return out + rest
    }
}
