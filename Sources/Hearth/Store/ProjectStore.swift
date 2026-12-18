import Foundation
import Observation

/// A named place to start sessions in: folder, model and settings chosen once.
/// Optional fields mean "use the app default", so changing a default still reaches projects that never set it.
struct Project: Codable, Identifiable, Equatable {
    var id = UUID()
    var name = ""
    /// Working directory; empty = the app's default folder.
    var folder = ""
    /// Model tag; empty = the app's default model.
    var model = ""
    var effort: Effort?
    var permissionMode: PermissionMode?
    var enabledGroups: [ToolGroup]?
    /// Text the model always gets in this project (appended to the end of the system prompt).
    var instructions = ""
    var createdAt = Date()
}

@MainActor
@Observable
final class ProjectStore {
    static let shared = ProjectStore()

    private(set) var projects: [Project] = []

    private static var fileURL: URL { AppSettings.supportDirectory.appendingPathComponent("projects.json") }

    private init() {
        // A missing or unreadable file simply means no projects.
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: Self.fileURL), let list = try? dec.decode([Project].self, from: data) {
            projects = list
        }
    }

    func project(id: UUID?) -> Project? {
        guard let id else { return nil }
        return projects.first { $0.id == id }
    }

    /// Names are matched ignoring case, so `--project` and the editor agree on what counts as the same one.
    func named(_ name: String) -> Project? {
        let wanted = name.trimmingCharacters(in: .whitespaces)
        return projects.first { $0.name.compare(wanted, options: .caseInsensitive) == .orderedSame }
    }

    /// Projects in the order the sidebar lists them.
    var sorted: [Project] { projects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }

    /// Adds the project, or replaces the one with the same id.
    func save(_ project: Project) {
        if let i = projects.firstIndex(where: { $0.id == project.id }) { projects[i] = project } else { projects.append(project) }
        write()
    }

    /// The project's sessions stay, outside any project.
    func delete(_ project: Project) {
        projects.removeAll { $0.id == project.id }
        for s in SessionStore.shared.sessions where s.projectID == project.id {
            s.projectID = nil
            SessionStore.shared.scheduleSave(s)
        }
        write()
    }

    private func write() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(projects) { try? data.write(to: Self.fileURL, options: .atomic) }
    }
}
