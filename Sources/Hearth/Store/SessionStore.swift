import Foundation
import Observation

/// All sessions, their persistence, and the current selection.
@MainActor
@Observable
final class SessionStore {
    static let shared = SessionStore()

    var sessions: [Session] = []
    var selectedID: UUID?

    @ObservationIgnored private var pendingSaves: [UUID: Task<Void, Never>] = [:]

    private static var directory: URL {
        let dir = AppSettings.supportDirectory.appendingPathComponent("sessions", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    var selected: Session? { sessions.first { $0.id == selectedID } }

    private init() {
        load()
        if sessions.isEmpty { _ = newSession() }
        selectedID = sessions.first?.id
    }

    private func load() {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.directory, includingPropertiesForKeys: nil)) ?? []
        var loaded: [Session] = []
        for f in files where f.pathExtension == "json" {
            guard let data = try? Data(contentsOf: f), let d = try? dec.decode(SessionData.self, from: data) else { continue }
            let s = Session(data: d)
            s.onChange = { [weak self] in self?.scheduleSave($0) }
            loaded.append(s)
        }
        sessions = loaded.sorted { $0.updatedAt > $1.updatedAt }
    }

    @discardableResult
    func newSession(in project: Project? = nil) -> Session {
        // Reuse an untouched empty session (of the same project) instead of piling up blanks.
        if let empty = sessions.first(where: { $0.messages.isEmpty && !$0.isBusy && $0.draft.isEmpty && $0.projectID == project?.id }) {
            selectedID = empty.id
            return empty
        }
        let settings = AppSettings.shared
        var d = SessionData()
        d.model = project.map(\.model).flatMap { $0.isEmpty ? nil : $0 } ?? settings.v.defaultModel
        d.permissionMode = project?.permissionMode ?? settings.v.defaultPermission
        d.effort = project?.effort ?? settings.v.modelProfiles[d.model]?.defaultEffort ?? settings.v.defaultEffort
        d.enabledGroups = project?.enabledGroups ?? settings.v.defaultGroups
        d.workingDirectory = settings.workingDirectory.path
        d.projectID = project?.id
        if let folder = project?.folder, !folder.isEmpty {
            let url = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            d.workingDirectory = url.path
        }
        let s = Session(data: d)
        s.onChange = { [weak self] in self?.scheduleSave($0) }
        sessions.insert(s, at: 0)
        selectedID = s.id
        return s
    }

    /// New session in the project of the selected one, if it has any (the button and ⌘N).
    @discardableResult
    func newSessionLikeSelected() -> Session {
        newSession(in: ProjectStore.shared.project(id: selected?.projectID))
    }

    func delete(_ session: Session) {
        session.stop()
        pendingSaves[session.id]?.cancel()
        pendingSaves[session.id] = nil
        try? FileManager.default.removeItem(at: fileURL(session.id))
        sessions.removeAll { $0.id == session.id }
        if selectedID == session.id { selectedID = sessions.first?.id }
        if sessions.isEmpty { _ = newSession() }
    }

    private func fileURL(_ id: UUID) -> URL { Self.directory.appendingPathComponent("\(id.uuidString).json") }

    /// Debounced write; encoding and I/O happen off the main thread.
    func scheduleSave(_ session: Session) {
        guard !session.messages.isEmpty else { return }
        pendingSaves[session.id]?.cancel()
        pendingSaves[session.id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled, let self else { return }
            let snapshot = session.data
            let url = self.fileURL(session.id)
            await Task.detached(priority: .utility) {
                let enc = JSONEncoder()
                enc.dateEncodingStrategy = .iso8601
                if let data = try? enc.encode(snapshot) { try? data.write(to: url, options: .atomic) }
            }.value
        }
    }

    func saveAllNow() {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        for s in sessions where !s.messages.isEmpty {
            if let data = try? enc.encode(s.data) { try? data.write(to: fileURL(s.id), options: .atomic) }
        }
    }

    var busyCount: Int { sessions.filter(\.isBusy).count }
}
