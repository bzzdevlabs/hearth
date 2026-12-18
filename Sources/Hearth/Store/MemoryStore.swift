import Foundation
import Observation

/// Where a memory applies: everywhere, or in the sessions of one project.
enum MemoryScope: Hashable {
    case global
    case project(UUID)
}

/// One lasting fact, kept as a Markdown file the user can read and edit:
///
///     ---
///     name: Short name
///     description: One line saying what it is
///     updated: 2026-01-31T09:00:00Z
///     ---
///     …the text…
struct Memory: Identifiable, Equatable {
    var scope: MemoryScope
    var name: String
    var description: String
    var body: String
    var updated: Date
    /// File name without ".md".
    var slug: String

    var id: String {
        switch scope {
        case .global: return "global/" + slug
        case .project(let p): return p.uuidString + "/" + slug
        }
    }
}

struct MemoryError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
@Observable
final class MemoryStore {
    static let shared = MemoryStore()

    static let maxBody = 4000
    static let maxName = 60
    static let maxDescription = 150
    /// What the system prompt lists: enough to choose from, small enough for a slow model to re-read every turn.
    static let maxIndexEntries = 40
    static let maxIndexChars = 2500

    /// Bumped on every change so views that listed memories refresh.
    private(set) var version = 0

    static var root: URL { AppSettings.supportDirectory.appendingPathComponent("memory", isDirectory: true) }

    private init() {}

    func directory(_ scope: MemoryScope) -> URL {
        switch scope {
        case .global: return Self.root.appendingPathComponent("global", isDirectory: true)
        case .project(let id): return Self.root.appendingPathComponent("projects", isDirectory: true).appendingPathComponent(id.uuidString, isDirectory: true)
        }
    }

    // MARK: Reading

    /// Memories of one scope, most recently updated first. Files that cannot be read are skipped.
    func list(_ scope: MemoryScope) -> [Memory] {
        _ = version
        let dir = directory(scope)
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.filter { $0.pathExtension == "md" }
            .compactMap { Self.read($0, scope: scope) }
            .sorted { $0.updated != $1.updated ? $0.updated > $1.updated : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func find(_ name: String, in scope: MemoryScope) -> Memory? {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let slug = Self.slug(wanted)
        return list(scope).first { $0.slug == slug || $0.name.compare(wanted, options: .caseInsensitive) == .orderedSame }
    }

    /// How many memories apply to a session: those of its project and the global ones. Zero when memory is off.
    func counts(projectID: UUID?) -> (project: Int, global: Int) {
        guard AppSettings.shared.v.memoryEnabled else { return (0, 0) }
        let p = projectID.map { list(.project($0)).count } ?? 0
        return (p, list(.global).count)
    }

    // MARK: Writing

    /// Creates the memory, or replaces the one with the same name in the scope. Name and description are
    /// shortened to their limits; a body over the limit is refused, so no text is lost without the writer knowing.
    @discardableResult
    func save(scope: MemoryScope, name: String, description: String, body: String) throws -> Memory {
        let name = String(Self.oneLine(name).prefix(Self.maxName))
        let description = String(Self.oneLine(description).prefix(Self.maxDescription))
        let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw MemoryError(message: "A memory needs a name.") }
        guard !body.isEmpty else { throw MemoryError(message: "A memory needs some content.") }
        guard body.count <= Self.maxBody else {
            throw MemoryError(message: "The content is \(body.count) characters; the limit is \(Self.maxBody). Shorten it and keep only what matters later.")
        }
        let slug = Self.slug(name)
        let now = Date()
        let text = "---\nname: \(name)\ndescription: \(description)\nupdated: \(Self.stamp.string(from: now))\n---\n\(body)\n"
        let dir = directory(scope)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: dir.appendingPathComponent(slug + ".md"), atomically: true, encoding: .utf8)
        } catch {
            throw MemoryError(message: "Could not write the memory: \(error.localizedDescription)")
        }
        version += 1
        return Memory(scope: scope, name: name, description: description, body: body, updated: now, slug: slug)
    }

    /// Returns false when there was nothing to delete.
    @discardableResult
    func delete(_ memory: Memory) -> Bool {
        let url = directory(memory.scope).appendingPathComponent(memory.slug + ".md")
        let ok = (try? FileManager.default.removeItem(at: url)) != nil
        if ok { version += 1 }
        return ok
    }

    // MARK: Prompt

    /// The last part of the system prompt: when to save, and the list of what is saved. It goes after the project
    /// instructions so that everything before it stays identical from session to session and the server's cache of
    /// the prompt's start keeps serving. Empty when memory is off or the session cannot use the tools.
    func promptSection(projectID: UUID?, canSave: Bool, canRecall: Bool) -> String {
        guard AppSettings.shared.v.memoryEnabled, canSave || canRecall else { return "" }
        var p = "\n\n# Memory"
        if canSave {
            p += "\nSave lasting facts with remember: a preference the user states, or a fact about this project that will matter in later sessions and that its files do not already show. Never save secrets or details of one task. When the user says \"remember…\", save it."
        }
        guard canRecall else { return p }
        var lines: [String] = []
        var entries = 0, chars = 0
        // One budget for both lists, spent on the project's memories first.
        func add(_ heading: String, _ items: [Memory]) {
            var picked: [String] = []
            for m in items {
                let line = "- \(m.name)" + (m.description.isEmpty ? "" : ": \(m.description)")
                guard entries < Self.maxIndexEntries, chars + line.count <= Self.maxIndexChars else { break }
                entries += 1
                chars += line.count + 1
                picked.append(line)
            }
            if !picked.isEmpty { lines.append(heading); lines += picked }
        }
        if let projectID { add("Project:", list(.project(projectID))) }
        add("Global:", list(.global))
        if !lines.isEmpty {
            p += "\nSaved memories (read one in full with recall):\n" + lines.joined(separator: "\n")
        }
        return p
    }

    // MARK: Files

    private static let stamp: ISO8601DateFormatter = ISO8601DateFormatter()
    private static let dayOnly: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        return f
    }()

    static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// File name stem for a memory name: lowercase letters and digits joined by dashes.
    static func slug(_ name: String) -> String {
        var out = ""
        var pendingDash = false
        for ch in name.lowercased().folding(options: .diacriticInsensitive, locale: nil) {
            if ch.isASCII, ch.isLetter || ch.isNumber {
                if pendingDash, !out.isEmpty { out.append("-") }
                pendingDash = false
                out.append(ch)
            } else {
                pendingDash = true
            }
        }
        return out.isEmpty ? "memory" : String(out.prefix(60))
    }

    /// Parses a memory file. Front matter is optional so a note written by hand still counts: the file name
    /// stands in for the name. Nothing readable, nothing returned.
    static func read(_ url: URL, scope: MemoryScope) -> Memory? {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        let slug = url.deletingPathExtension().lastPathComponent
        var name = "", description = ""
        var updated: Date?
        var bodyStart = 0
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            for line in lines[1..<end] {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                switch key {
                case "name": name = value
                case "description": description = value
                case "updated": updated = stamp.date(from: value) ?? dayOnly.date(from: value)
                default: break
                }
            }
            bodyStart = end + 1
        }
        let body = lines[bodyStart...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        if name.isEmpty { name = slug }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return Memory(scope: scope, name: name, description: description, body: body, updated: updated ?? modified ?? .distantPast, slug: slug)
    }
}
