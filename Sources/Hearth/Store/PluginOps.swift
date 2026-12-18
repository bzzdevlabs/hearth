import Foundation

// Changing the plugin store: adding marketplaces, installing, removing. Used by the command line only.

enum PluginProcess {
    /// A real git, as `Git.binary` finds it; the system stub is the last resort.
    static var git: String { Git.binary ?? "/usr/bin/git" }

    /// Runs a program and returns its exit status with stdout and stderr together.
    static func run(_ exe: String, _ args: [String], cwd: URL? = nil) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        p.currentDirectoryURL = cwd
        // A git that would ask for a password must fail instead of waiting on a terminal nobody sees.
        p.environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { _, new in new }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (127, "\(exe): \(error.localizedDescription)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func git(_ args: [String], in dir: URL? = nil) throws -> String {
        let r = run(git, args, cwd: dir)
        guard r.status == 0 else { throw PluginError("git \(args.first ?? "") failed: \(r.output.isEmpty ? "exit \(r.status)" : String(r.output.suffix(400)))") }
        return r.output
    }
}

/// What `prepareInstall` found, before anything is copied into the cache.
struct PluginInstallPlan {
    var name: String
    var marketplace: String
    var version: String
    /// Where the plugin's files are right now (the marketplace, or a temporary checkout).
    var sourceDirectory: URL
    /// A temporary checkout to delete afterwards.
    var staging: URL?
    var destination: URL
    var components: PluginComponents
    var description: String
    var id: String { "\(name)@\(marketplace)" }
}

extension PluginStore {
    private static var stagingDirectory: URL { root.appendingPathComponent(".staging", isDirectory: true) }

    private func requireOnline(_ offline: Bool, _ what: String) throws {
        if offline { throw PluginError("Offline mode is on in Hearth's settings, so \(what) cannot be fetched. Turn it off, or use a local folder.") }
    }

    // MARK: Marketplaces

    /// Adds (or replaces) a marketplace from a folder, `owner/repo[#ref]` or a git URL.
    @discardableResult
    func addMarketplace(_ source: String, offline: Bool) throws -> KnownMarketplace {
        let fm = FileManager.default
        var ref: String?
        var target = source
        if let hash = source.lastIndex(of: "#"), !source.hasPrefix("/"), !source.hasPrefix(".") && !source.hasPrefix("~") {
            ref = String(source[source.index(after: hash)...])
            target = String(source[..<hash])
        }
        let record: KnownMarketplace
        let isPath = source.hasPrefix("/") || source.hasPrefix(".") || source.hasPrefix("~")
        var isDir: ObjCBool = false
        if isPath || (fm.fileExists(atPath: source, isDirectory: &isDir) && isDir.boolValue) {
            let url = URL(fileURLWithPath: (source as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { throw PluginError("\(url.path) is not a folder.") }
            switch PluginFormat.readMarketplace(at: url) {
            case .failure(let e): throw e
            case .success(let m): record = KnownMarketplace(name: m.name, kind: "directory", source: url.path, ref: nil, installLocation: url.path)
            }
        } else {
            let cloneURL: String
            var kind = "git"
            if target.contains("://") || target.hasPrefix("git@") {
                cloneURL = target
            } else if target.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil {
                cloneURL = "https://github.com/\(target).git"
                kind = "github"
            } else {
                throw PluginError("“\(source)” is not an existing folder, an owner/repo on GitHub or a git URL.")
            }
            try requireOnline(offline, "“\(source)”")
            let tmp = Self.stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: Self.stagingDirectory, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: tmp) }
            try PluginProcess.git(["clone", "--quiet", "--depth", "1"] + (ref.map { ["--branch", $0] } ?? []) + ["--", cloneURL, tmp.path])
            switch PluginFormat.readMarketplace(at: tmp) {
            case .failure(let e): throw e
            case .success(let m):
                let dest = Self.marketplacesDirectory.appendingPathComponent(m.name, isDirectory: true)
                try fm.createDirectory(at: Self.marketplacesDirectory, withIntermediateDirectories: true)
                try? fm.removeItem(at: dest)
                try fm.moveItem(at: tmp, to: dest)
                record = KnownMarketplace(name: m.name, kind: kind, source: target, ref: ref, installLocation: dest.path)
            }
        }
        marketplaces.removeAll { $0.name == record.name }
        marketplaces.append(record)
        marketplaces.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        try save()
        return record
    }

    /// Removes a marketplace together with the plugins installed from it; returns their ids.
    @discardableResult
    func removeMarketplace(_ name: String) throws -> [String] {
        guard let m = marketplace(named: name) else { throw PluginError("No marketplace named “\(name)”.") }
        let gone = installed.filter { $0.marketplace == name }.map(\.id)
        for id in gone { try uninstall(id) }
        if m.kind != "directory" { try? Self.remove(URL(fileURLWithPath: m.installLocation, isDirectory: true), inside: Self.marketplacesDirectory, depth: 1) }
        marketplaces.removeAll { $0.name == name }
        try save()
        return gone
    }

    /// Brings clones up to date and re-reads folders. One result per marketplace: its plugin count, or why it failed.
    func updateMarketplaces(only name: String?, offline: Bool) throws -> [(name: String, result: Result<Int, PluginError>)] {
        let targets = marketplaces.filter { name == nil || $0.name == name }
        if let name, targets.isEmpty { throw PluginError("No marketplace named “\(name)”.") }
        return targets.map { m in
            do {
                if m.kind != "directory" {
                    try requireOnline(offline, "updates for “\(m.name)”")
                    let dir = URL(fileURLWithPath: m.installLocation, isDirectory: true)
                    // The clone is ours and shallow: fetch the tip and move to it, which cannot conflict.
                    try PluginProcess.git(["fetch", "--quiet", "--depth", "1", "origin", m.ref ?? "HEAD"], in: dir)
                    try PluginProcess.git(["reset", "--quiet", "--hard", "FETCH_HEAD"], in: dir)
                }
                switch manifest(of: m) {
                case .success(let manifest): return (m.name, .success(manifest.entries.count))
                case .failure(let e): return (m.name, .failure(e))
                }
            } catch {
                return (m.name, .failure(error as? PluginError ?? PluginError(error.localizedDescription)))
            }
        }
    }

    // MARK: Installing

    /// Finds the plugin and puts its files where they can be read, without installing anything yet.
    /// Call `discard` on the plan if it is not committed.
    func prepareInstall(_ spec: String, offline: Bool) throws -> PluginInstallPlan {
        let parts = spec.split(separator: "@", maxSplits: 1).map(String.init)
        guard let pluginName = parts.first, !pluginName.isEmpty else { throw PluginError("Give the plugin as name@marketplace.") }
        var market: KnownMarketplace
        if parts.count == 2 {
            guard let m = marketplace(named: parts[1]) else { throw PluginError("No marketplace named “\(parts[1])”. Add it with: Hearth plugin marketplace add <source>") }
            market = m
        } else {
            // A plain loop: with a multi-statement closure, Swift 6.3 resolves `filter` to Foundation's
            // Predicate overload and refuses to compile.
            var holders: [KnownMarketplace] = []
            for m in marketplaces {
                if case .success(let found) = manifest(of: m), found.entries.contains(where: { $0.name == pluginName }) { holders.append(m) }
            }
            guard holders.count == 1 else {
                throw PluginError(holders.isEmpty ? "No marketplace has a plugin named “\(pluginName)”." : "Several marketplaces have “\(pluginName)”: give name@marketplace.")
            }
            market = holders[0]
        }
        let manifest = try manifest(of: market).get()
        guard let entry = manifest.entries.first(where: { $0.name == pluginName }) else {
            throw PluginError("Marketplace \(market.name) has no plugin named “\(pluginName)”.")
        }
        let fm = FileManager.default
        var source: URL
        var staging: URL?
        var sha: String?
        func clone(_ url: String, ref: String?, sha wanted: String?) throws -> URL {
            try requireOnline(offline, "plugin “\(pluginName)”")
            let tmp = Self.stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
            staging = tmp
            // fetch + checkout takes a branch, a tag or a commit alike, and still copies only one commit.
            try PluginProcess.git(["init", "--quiet"], in: tmp)
            try PluginProcess.git(["remote", "add", "origin", url], in: tmp)
            try PluginProcess.git(["fetch", "--quiet", "--depth", "1", "origin", wanted ?? ref ?? "HEAD"], in: tmp)
            try PluginProcess.git(["checkout", "--quiet", "FETCH_HEAD"], in: tmp)
            sha = try? PluginProcess.git(["rev-parse", "--short=12", "HEAD"], in: tmp)
            return tmp
        }
        func within(_ base: URL, _ rel: String) throws -> URL {
            let u = base.appendingPathComponent(rel).standardizedFileURL
            guard u.path.hasPrefix(base.standardizedFileURL.path + "/") || u.path == base.standardizedFileURL.path else {
                throw PluginError("The plugin path “\(rel)” points outside its source.")
            }
            return u
        }
        do {
            switch entry.source {
            case .relative(let rel): source = try within(URL(fileURLWithPath: market.installLocation, isDirectory: true), rel)
            case .github(let repo, let ref, let wanted): source = try clone("https://github.com/\(repo).git", ref: ref, sha: wanted)
            case .git(let url, let ref, let wanted): source = try clone(url, ref: ref, sha: wanted)
            case .gitSubdir(let url, let path, let ref, let wanted): source = try within(try clone(url, ref: ref, sha: wanted), path)
            case .unsupported(let kind):
                throw PluginError("“\(pluginName)” comes from a \(kind) source, which Hearth does not support (only folders in the marketplace, github, url and git-subdir sources).")
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else { throw PluginError("The plugin folder does not exist: \(source.path)") }
            let pluginJSON = PluginFormat.readJSON(source.appendingPathComponent(".claude-plugin/plugin.json"))
            let version = (pluginJSON?["version"] as? String) ?? entry.version ?? sha ?? "unknown"
            let id = "\(pluginName)@\(market.name)"
            let dest = Self.cacheDirectory.appendingPathComponent("\(market.name)/\(pluginName)/\(PluginFormat.folderName(forVersion: version))", isDirectory: true)
            let components = PluginFormat.loadComponents(pluginID: id, root: source, installRoot: dest, dataDir: Self.dataDirectory(for: id), entry: entry)
            return PluginInstallPlan(name: pluginName, marketplace: market.name, version: version, sourceDirectory: source, staging: staging,
                                     destination: dest, components: components, description: (pluginJSON?["description"] as? String) ?? entry.description)
        } catch {
            if let staging { try? fm.removeItem(at: staging) }
            throw error
        }
    }

    func discard(_ plan: PluginInstallPlan) {
        if let s = plan.staging { try? FileManager.default.removeItem(at: s) }
    }

    /// Deletes a plugin's folder, and only that: the path comes from a manifest or from a file anyone can edit,
    /// so anything that is not strictly inside the cache is refused rather than removed.
    private func removeFromCache(_ url: URL) throws {
        try Self.remove(url, inside: Self.cacheDirectory, depth: 2)
    }

    /// Removes `url` only when it lies at least `depth` folders below `root`.
    static func remove(_ url: URL, inside root: URL, depth: Int) throws {
        // macOS names some folders two ways (/tmp and /private/tmp) and only shortens paths that exist:
        // compare both in the same form, or a folder that was just removed looks like it is elsewhere.
        func plain(_ u: URL) -> String {
            let p = u.standardizedFileURL.path
            return p.hasPrefix("/private/") ? String(p.dropFirst("/private".count)) : p
        }
        let target = plain(url), base = plain(root)
        guard target.hasPrefix(base + "/"), target.dropFirst(base.count + 1).split(separator: "/").count >= depth else {
            throw PluginError("Refusing to remove \(target): it is not a plugin folder of this app.")
        }
        try? FileManager.default.removeItem(atPath: target)
    }

    /// Copies the plugin into the cache and records it as enabled (a plugin installed before is replaced).
    @discardableResult
    func commit(_ plan: PluginInstallPlan) throws -> InstalledPlugin {
        defer { discard(plan) }
        let fm = FileManager.default
        try removeFromCache(plan.destination.deletingLastPathComponent())
        try fm.createDirectory(at: plan.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.copyItem(at: plan.sourceDirectory, to: plan.destination)
        try? fm.removeItem(at: plan.destination.appendingPathComponent(".git"))
        try fm.createDirectory(at: Self.dataDirectory(for: plan.id), withIntermediateDirectories: true)
        let record = InstalledPlugin(name: plan.name, marketplace: plan.marketplace, version: plan.version, installPath: plan.destination.path, enabled: true)
        installed.removeAll { $0.id == record.id }
        installed.append(record)
        installed.sort { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        try save()
        return record
    }

    func uninstall(_ spec: String) throws {
        let p = try find(spec)
        let fm = FileManager.default
        try removeFromCache(URL(fileURLWithPath: (p.installPath as NSString).deletingLastPathComponent, isDirectory: true))
        try? Self.remove(Self.dataDirectory(for: p.id), inside: Self.root.appendingPathComponent("data", isDirectory: true), depth: 1)
        installed.removeAll { $0.id == p.id }
        try save()
    }

    @discardableResult
    func setEnabled(_ spec: String, _ on: Bool) throws -> InstalledPlugin {
        let p = try find(spec)
        guard let i = installed.firstIndex(where: { $0.id == p.id }) else { throw PluginError("\(spec) is not installed.") }
        installed[i].enabled = on
        try save()
        return installed[i]
    }
}
