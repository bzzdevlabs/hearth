import Foundation

/// `Hearth plugin …`: installing and managing marketplaces and plugins without a window.
///
/// Called first thing in the process (see `Launcher`), before any UI exists, so it opens no window and shows
/// no Dock icon. It prints to stdout, errors to stderr, and exits with a status code.
enum PluginCLI {
    static let usage = """
    Usage: Hearth plugin <command>

      marketplace add <source>      add a marketplace: a folder, owner/repo[#ref] on GitHub, or a git URL
      marketplace list [--json]     list marketplaces
      marketplace remove <name>     remove a marketplace and the plugins installed from it
      marketplace update [name]     fetch the latest of a marketplace (all when no name)
      install <name>@<marketplace> [-y]   show what a plugin contains, then install it (-y: no question)
      uninstall <name>[@<marketplace>]
      enable <name>[@<marketplace>]
      disable <name>[@<marketplace>]
      list [--json] [--available]   installed plugins (--available: everything the marketplaces offer)
      help

    Add --data-dir <folder> to use another settings folder. Installing a plugin means trusting its author.
    """

    /// Runs the command and exits when the arguments start with `plugin`; returns otherwise.
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.first == "plugin" else { return }
        let status = MainActor.assumeIsolated { Runner().run(Array(args.dropFirst())) }
        fflush(stdout)
        exit(status)
    }

    @MainActor
    private struct Runner {
        let store = PluginStore.shared
        var offline: Bool { AppSettings.shared.v.offline }

        func out(_ s: String) { print(s) }
        func fail(_ s: String, _ code: Int32 = 1) -> Int32 {
            FileHandle.standardError.write(Data("Hearth plugin: \(s)\n".utf8))
            return code
        }
        func json(_ value: Any) {
            let data = (try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])) ?? Data("[]".utf8)
            let text = String(decoding: data, as: UTF8.self)
            out(text.allSatisfy { "[]{} \n".contains($0) } ? (text.contains("[") ? "[]" : "{}") : text)
        }

        func run(_ raw: [String]) -> Int32 {
            // --data-dir is read from the process arguments by the settings; here it is only taken out of the way.
            var words: [String] = []
            var flags = Set<String>()
            var i = 0
            while i < raw.count {
                let a = raw[i]
                if a == "--data-dir" { i += 2; continue }
                if a.hasPrefix("-") && a != "-" { flags.insert(a == "--yes" ? "-y" : a) } else { words.append(a) }
                i += 1
            }
            let known: Set<String> = ["--json", "--available", "-y", "--help", "-h"]
            if let bad = flags.first(where: { !known.contains($0) }) { return fail("unknown option \(bad). Try: Hearth plugin help", 2) }
            guard let cmd = words.first else { out(usage); return flags.contains("--help") ? 0 : 2 }
            if flags.contains("--help") || flags.contains("-h") || cmd == "help" { out(usage); return 0 }
            let rest = Array(words.dropFirst())
            do {
                switch cmd {
                case "marketplace": return try marketplaceCommand(rest, flags)
                case "install": return try install(rest, flags)
                case "uninstall", "remove":
                    guard rest.count == 1 else { return fail("usage: Hearth plugin uninstall <name>[@marketplace]", 2) }
                    let p = try store.find(rest[0])
                    try store.uninstall(p.id)
                    out("Uninstalled \(p.id).")
                case "enable", "disable":
                    guard rest.count == 1 else { return fail("usage: Hearth plugin \(cmd) <name>[@marketplace]", 2) }
                    let p = try store.setEnabled(rest[0], cmd == "enable")
                    out("\(cmd == "enable" ? "Enabled" : "Disabled") \(p.id).")
                case "list": list(flags)
                default: return fail("unknown command “\(cmd)”. Try: Hearth plugin help", 2)
                }
                return 0
            } catch {
                return fail(error.localizedDescription)
            }
        }

        // MARK: Marketplaces

        func marketplaceCommand(_ words: [String], _ flags: Set<String>) throws -> Int32 {
            guard let sub = words.first else { return fail("usage: Hearth plugin marketplace add|list|remove|update", 2) }
            let rest = Array(words.dropFirst())
            switch sub {
            case "add":
                guard rest.count == 1 else { return fail("usage: Hearth plugin marketplace add <folder | owner/repo[#ref] | git URL>", 2) }
                let m = try store.addMarketplace(rest[0], offline: offline)
                let count = (try? store.manifest(of: m).get().entries.count) ?? 0
                out("Added marketplace \(m.name) (\(count) plugin\(count == 1 ? "" : "s")). Install one with: Hearth plugin install <name>@\(m.name)")
            case "list":
                let rows = store.marketplaces.map { m -> [String: Any] in
                    var r: [String: Any] = ["name": m.name, "kind": m.kind, "source": m.source, "installLocation": m.installLocation,
                                            "plugins": (try? store.manifest(of: m).get().entries.count) ?? 0]
                    if let ref = m.ref { r["ref"] = ref }
                    return r
                }
                if flags.contains("--json") { json(rows); break }
                if rows.isEmpty { out("No marketplaces. Add one with: Hearth plugin marketplace add <source>") }
                for r in rows { out("\(r["name"]!)  \(r["source"]!)  \(r["plugins"]!) plugins") }
            case "remove", "rm":
                guard rest.count == 1 else { return fail("usage: Hearth plugin marketplace remove <name>", 2) }
                let gone = try store.removeMarketplace(rest[0])
                out("Removed marketplace \(rest[0])" + (gone.isEmpty ? "." : " and uninstalled \(gone.joined(separator: ", ")).")) 
            case "update":
                guard rest.count <= 1 else { return fail("usage: Hearth plugin marketplace update [name]", 2) }
                var status: Int32 = 0
                for r in try store.updateMarketplaces(only: rest.first, offline: offline) {
                    switch r.result {
                    case .success(let n): out("Updated \(r.name): \(n) plugin\(n == 1 ? "" : "s").")
                    case .failure(let e): status = fail("\(r.name): \(e.message)")
                    }
                }
                if store.marketplaces.isEmpty { out("No marketplaces.") }
                return status
            default: return fail("unknown marketplace command “\(sub)”. Try: Hearth plugin help", 2)
            }
            return 0
        }

        // MARK: Install

        func install(_ words: [String], _ flags: Set<String>) throws -> Int32 {
            guard words.count == 1 else { return fail("usage: Hearth plugin install <name>@<marketplace> [-y]", 2) }
            let yes = flags.contains("-y")
            if !yes && isatty(0) == 0 { return fail("not a terminal, so I cannot ask for confirmation. Check the plugin first, then run again with -y.") }
            let plan = try store.prepareInstall(words[0], offline: offline)
            let c = plan.components
            out("\(plan.id) \(plan.version)" + (plan.description.isEmpty ? "" : " — \(plan.description)"))
            func n(_ k: Int, _ word: String) -> String { "\(k) \(word)\(k == 1 ? "" : "s")" }
            out("Contains: \(n(c.skills.count, "skill")), \(n(c.commands.count, "command")), \(n(c.agents.count, "agent")), \(n(c.hooks.count, "hook event")), \(n(c.mcpServers.count, "MCP server")).")
            out("Hearth uses skills and commands; agents and hooks are not used yet.")
            if !c.mcpServers.isEmpty {
                out("MCP servers (programs this plugin wants to run on your Mac, with your rights):")
                for s in c.mcpServers {
                    out("  \(s.name): \(s.commandLine)" + (s.env.isEmpty ? "" : "   [env: \(s.env.keys.sorted().joined(separator: ", "))]"))
                }
            }
            out("Installing a plugin means trusting its author.")
            if !yes {
                print("Install? [y/N] ", terminator: "")
                fflush(stdout)
                let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                guard answer == "y" || answer == "yes" else {
                    store.discard(plan)
                    out("Not installed.")
                    return 1
                }
            }
            let record = try store.commit(plan)
            out("Installed \(record.id) \(record.version) (enabled).")
            return 0
        }

        // MARK: List

        func list(_ flags: Set<String>) {
            func row(_ p: InstalledPlugin) -> [String: Any] {
                ["id": p.id, "name": p.name, "marketplace": p.marketplace, "version": p.version, "enabled": p.enabled, "installPath": p.installPath]
            }
            var available: [[String: Any]] = []
            if flags.contains("--available") {
                for m in store.marketplaces {
                    guard case .success(let manifest) = store.manifest(of: m) else { continue }
                    for e in manifest.entries {
                        available.append(["id": "\(e.name)@\(m.name)", "name": e.name, "marketplace": m.name, "description": e.description,
                                          "version": e.version ?? NSNull(), "installed": store.installed.contains { $0.id == "\(e.name)@\(m.name)" }])
                    }
                }
            }
            let installed = store.installed.map(row)
            if flags.contains("--json") {
                json(flags.contains("--available") ? ["installed": installed, "available": available] as [String: Any] : installed)
                return
            }
            if installed.isEmpty { out("No plugins installed.") }
            for p in store.installed { out("\(p.id)  \(p.version)  \(p.enabled ? "enabled" : "disabled")") }
            if flags.contains("--available") {
                out(available.isEmpty ? "Nothing available." : "Available:")
                for a in available { out("  \(a["id"]!)\((a["installed"] as? Bool) == true ? "  (installed)" : "")  \(a["description"]!)") }
            }
        }
    }
}
