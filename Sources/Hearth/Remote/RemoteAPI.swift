import Foundation

/// The application messages of docs/remote-control.md §7, served on authenticated channels. Exactly the listed
/// operations: nothing here changes a session's permission mode, tools, model or folder, or any setting.
@MainActor
final class RemoteAPI {
    /// What a channel last received about its watched session.
    struct WatchState {
        let session: UUID
        var ids: [UUID]
        var fingerprints: [Int]
        var meta: Int
    }

    static let textCap = 60_000
    static let thinkingCap = 8_000
    static let resultCap = 4_000
    static let previewCap = 2_000
    static let detailCap = 20_000
    static let snapshotCount = 40
    static let historyLimit = 50
    static let sendCap = 100_000
    /// Room for messages in one frame (the plaintext limit is 256 KiB; the rest of a snapshot is small).
    static let frameBudget = 200_000

    let channels: RemoteChannels
    private var store: RemoteStore { channels.store }
    private var timer: Timer?

    init(channels: RemoteChannels) {
        self.channels = channels
    }

    // MARK: Updates

    /// Runs the update timer only while someone is connected.
    func channelsChanged() {
        let anyone = !channels.authenticatedChannels.isEmpty
        if anyone, timer == nil {
            let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !anyone, let t = timer {
            t.invalidate()
            timer = nil
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func tick() {
        let live = channels.authenticatedChannels
        guard !live.isEmpty else {
            stop()
            return
        }
        var summaries: [[String: Any]]?
        var summariesFP = 0
        for c in live {
            if c.helloDone {
                if summaries == nil {
                    let list = sessionSummaries()
                    summaries = list.items
                    summariesFP = list.fingerprint
                }
                if c.sessionsFingerprint != summariesFP, let summaries {
                    c.sessionsFingerprint = summariesFP
                    channels.sendMessage(c, ["ev": "sessions", "sessions": summaries])
                }
            }
            if let w = c.watch {
                guard let session = session(w.session) else {
                    c.watch = nil
                    continue
                }
                if let update = update(session, since: w, channel: c) {
                    var ev = update
                    ev["ev"] = "session"
                    channels.sendMessage(c, ev)
                }
            }
        }
    }

    // MARK: Requests

    func handle(_ c: RemoteChannels.Channel, _ request: [String: Any]) {
        guard let id = RemoteJSON.int(request["id"]) else { return }
        let op = request["op"] as? String ?? ""
        func answer(_ fields: [String: Any]) {
            var a = fields
            a["re"] = id
            a["ok"] = true
            channels.sendMessage(c, a)
        }
        func refuse(_ text: String) {
            channels.sendMessage(c, ["re": id, "ok": false, "error": text])
        }
        func target() -> Session? {
            let wanted: UUID? = (request["session"] as? String).flatMap { (t: String) -> UUID? in UUID(uuidString: t) }
            guard let wanted, let s = session(wanted) else {
                refuse("This session no longer exists.")
                return nil
            }
            return s
        }

        switch op {
        case "hello":
            let list = sessionSummaries()
            c.helloDone = true
            c.sessionsFingerprint = list.fingerprint
            var account: [String: Any] = [:]
            if let a = store.account { account = ["name": a.name, "email": a.email] }
            answer(["host": ["name": RemoteControl.macName, "version": Updater.currentVersion],
                    "account": account,
                    "device": ["id": c.deviceID, "name": c.deviceName],
                    "sessions": list.items,
                    "projects": projectList()])

        case "watch":
            guard let s = target() else { return }
            let (snapshot, state) = self.snapshot(s)
            c.watch = state
            answer(["snapshot": snapshot])

        case "unwatch":
            c.watch = nil
            answer([:])

        case "history":
            guard let s = target() else { return }
            let visible = visibleMessages(s)
            let before = min(max(RemoteJSON.int(request["before"]) ?? visible.count, 0), visible.count)
            let limit = min(max(RemoteJSON.int(request["limit"]) ?? Self.historyLimit, 0), Self.historyLimit)
            let from = max(0, before - limit)
            let fitted = fit(visible, range: from..<before)
            answer(["messages": fitted.items, "from": fitted.from])

        case "send":
            guard let s = target() else { return }
            let text = (request["text"] as? String) ?? ""
            if s.isBusy { return refuse("The session is busy. Wait for it to finish or stop it.") }
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return refuse("The message is empty.") }
            if text.count > Self.sendCap { return refuse("The message is longer than 100,000 characters.") }
            if s.model.isEmpty { return refuse("The session has no model.") }
            s.send(text)
            guard s.isBusy else { return refuse("The message could not be sent.") }
            store.log(device: c.deviceName, "sent a message (\(text.count) characters) to “\(s.title)”")
            answer([:])

        case "stop":
            guard let s = target() else { return }
            let wasBusy = s.isBusy
            s.stop()
            if wasBusy { store.log(device: c.deviceName, "stopped “\(s.title)”") }
            answer([:])

        case "approve":
            guard let s = target() else { return }
            let wanted = request["approval"] as? String ?? ""
            var found: PendingApproval?
            for a in s.approvals where a.id.uuidString == wanted { found = a }
            guard let approval = found else { return refuse("This permission prompt was already answered.") }
            let decision: ApprovalDecision
            let words: String
            switch request["decision"] as? String {
            case "once": decision = .allowOnce; words = "allowed once"
            case "always": decision = .allowAlways; words = "always allowed"
            case "deny": decision = .deny; words = "denied"
            default: return refuse("Unknown decision.")
            }
            s.resolve(approval, decision)
            store.log(device: c.deviceName, "\(words) \(approval.toolName) in “\(s.title)”")
            answer([:])

        case "new":
            var project: Project?
            if let pid = request["project"] as? String {
                guard let p = UUID(uuidString: pid).flatMap({ (u: UUID) -> Project? in ProjectStore.shared.project(id: u) }) else {
                    return refuse("This project no longer exists.")
                }
                project = p
            }
            // The window at the Mac should not jump to the new session.
            let sessions = SessionStore.shared
            let previous = sessions.selectedID
            let s = sessions.newSession(in: project)
            if let previous { sessions.selectedID = previous }
            store.log(device: c.deviceName, "started a session" + (project.map { " in \($0.name)" } ?? ""))
            answer(["session": s.id.uuidString])

        default:
            refuse("Unknown request.")
        }
    }

    // MARK: Encoding

    private func session(_ id: UUID) -> Session? {
        SessionStore.shared.sessions.first { $0.id == id }
    }

    private static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }

    private static func cap(_ s: String, _ n: Int) -> String {
        s.count > n ? String(s.prefix(n)) : s
    }

    private static func stateName(_ s: SessionState) -> String {
        switch s {
        case .idle: return "idle"
        case .running: return "running"
        case .waitingApproval: return "waitingApproval"
        }
    }

    private func projectList() -> [[String: Any]] {
        var out: [[String: Any]] = []
        for p in ProjectStore.shared.sorted { out.append(["id": p.id.uuidString, "name": p.name]) }
        return out
    }

    private func sessionSummaries() -> (items: [[String: Any]], fingerprint: Int) {
        let sorted = SessionStore.shared.sessions.sorted { $0.updatedAt > $1.updatedAt }
        var items: [[String: Any]] = []
        var h = Hasher()
        for s in sorted {
            let project = s.project?.name
            let model = ModelNames.display(s.model)
            let folder = s.workingDirectory.lastPathComponent
            let state = Self.stateName(s.state)
            let updated = Self.ms(s.updatedAt)
            items.append(["id": s.id.uuidString, "title": s.title, "state": state, "updatedAt": updated, "model": model,
                          "project": project ?? NSNull(), "folder": folder, "approvals": s.approvals.count])
            h.combine(s.id)
            h.combine(s.title)
            h.combine(state)
            h.combine(updated)
            h.combine(model)
            h.combine(project)
            h.combine(folder)
            h.combine(s.approvals.count)
        }
        return (items, h.finalize())
    }

    /// The messages the transcript shows: user and assistant (tool output travels in the calls).
    private func visibleMessages(_ s: Session) -> [ChatMessage] {
        var out: [ChatMessage] = []
        for m in s.messages where TranscriptBuilder.isVisible(m) && (m.role == .user || m.role == .assistant) { out.append(m) }
        return out
    }

    private static func call(_ c: ToolCall, lean: Bool) -> [String: Any] {
        var d: [String: Any] = ["id": c.id, "name": c.name, "title": cap(StepSummary.title(c), 500), "status": c.status.rawValue]
        if let p = c.preview { d["preview"] = cap(p, previewCap) }
        if let r = c.result {
            if lean {
                d["truncated"] = true
            } else {
                d["result"] = cap(r, resultCap)
                if r.count > resultCap { d["truncated"] = true }
            }
        }
        return d
    }

    /// `lean`: the version used when a message alone would not fit a frame (shorter text, no call output).
    static func message(_ m: ChatMessage, index: Int, lean: Bool = false) -> [String: Any] {
        var d: [String: Any] = ["id": m.id.uuidString, "index": index, "role": m.role == .user ? "user" : "assistant",
                                "text": cap(m.content, lean ? textCap / 4 : textCap), "images": m.images.count, "at": ms(m.createdAt)]
        let thinking = m.thinking.trimmingCharacters(in: .whitespacesAndNewlines)
        if !thinking.isEmpty { d["thinking"] = cap(thinking, lean ? thinkingCap / 4 : thinkingCap) }
        if !m.toolCalls.isEmpty {
            var calls: [[String: Any]] = []
            for c in m.toolCalls { calls.append(call(c, lean: lean)) }
            d["calls"] = calls
        }
        if let a = m.attachments, !a.isEmpty {
            var names: [String] = []
            for p in a { names.append((p.hasSuffix("/") ? String(p.dropLast()) : p).components(separatedBy: "/").last ?? p) }
            d["attachments"] = names
        }
        if m.isError { d["error"] = true }
        return d
    }

    private static func size(_ o: [String: Any]) -> Int { RemoteJSON.data(o)?.count ?? 0 }

    /// Messages of `range`, newest kept first when they do not all fit in one frame.
    private func fit(_ visible: [ChatMessage], range: Range<Int>) -> (items: [[String: Any]], from: Int) {
        let budget = Self.frameBudget
        var items: [[String: Any]] = []
        var used = 0
        var from = range.upperBound
        var i = range.upperBound - 1
        while i >= range.lowerBound {
            var m = Self.message(visible[i], index: i)
            var n = Self.size(m)
            if n > budget / 2 {
                m = Self.message(visible[i], index: i, lean: true)
                n = Self.size(m)
            }
            if used + n > budget, !items.isEmpty { break }
            items.append(m)
            used += n
            from = i
            i -= 1
        }
        items.reverse()
        return (items, from)
    }

    private static func fingerprint(_ m: ChatMessage) -> Int {
        var h = Hasher()
        h.combine(m.id)
        h.combine(m.content.utf8.count)
        h.combine(m.thinking.utf8.count)
        h.combine(m.isError)
        h.combine(m.images.count)
        for c in m.toolCalls {
            h.combine(c.id)
            h.combine(c.status.rawValue)
            h.combine(c.result?.utf8.count ?? -1)
            h.combine(c.label)
            h.combine(c.preview?.utf8.count ?? -1)
        }
        return h.finalize()
    }

    private func approvals(_ s: Session) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for a in s.approvals {
            var d: [String: Any] = ["id": a.id.uuidString, "tool": a.toolName, "preview": Self.cap(a.preview, Self.previewCap),
                                    "detail": Self.cap(a.detail, Self.detailCap), "risk": a.risk.rawValue]
            if let agent = a.agentLabel { d["agent"] = agent }
            out.append(d)
        }
        return out
    }

    private func tasks(_ s: Session) -> [[String: Any]] {
        var out: [[String: Any]] = []
        for t in s.tasks { out.append(["title": t.title, "status": t.status.rawValue]) }
        return out
    }

    /// The live message gets the index it will have once it completes.
    private func liveMessage(_ s: Session, total: Int) -> Any {
        guard let live = s.live else { return NSNull() }
        var m = Self.message(live, index: total)
        if Self.size(m) > Self.frameBudget / 2 { m = Self.message(live, index: total, lean: true) }
        return m
    }

    /// Everything of the session's state an update carries besides the message list.
    private func metaFingerprint(_ s: Session, total: Int) -> Int {
        var h = Hasher()
        h.combine(s.title)
        h.combine(Self.stateName(s.state))
        h.combine(s.statusText)
        h.combine(s.errorText)
        h.combine(total)
        if let live = s.live {
            h.combine(Self.fingerprint(live))
            h.combine(live.content.hashValue)
            h.combine(live.thinking.hashValue)
        } else {
            h.combine(0)
        }
        for a in s.approvals { h.combine(a.id) }
        for t in s.tasks {
            h.combine(t.title)
            h.combine(t.status.rawValue)
        }
        return h.finalize()
    }

    private func header(_ s: Session, total: Int) -> [String: Any] {
        var d: [String: Any] = ["session": s.id.uuidString, "title": s.title, "state": Self.stateName(s.state), "status": s.statusText,
                                "total": total, "live": liveMessage(s, total: total), "approvals": approvals(s), "tasks": tasks(s)]
        if let e = s.errorText { d["error"] = e }
        return d
    }

    private func baseline(_ s: Session, _ visible: [ChatMessage]) -> WatchState {
        var ids: [UUID] = []
        var fps: [Int] = []
        ids.reserveCapacity(visible.count)
        fps.reserveCapacity(visible.count)
        for m in visible {
            ids.append(m.id)
            fps.append(Self.fingerprint(m))
        }
        return WatchState(session: s.id, ids: ids, fingerprints: fps, meta: metaFingerprint(s, total: visible.count))
    }

    private func snapshot(_ s: Session) -> ([String: Any], WatchState) {
        let visible = visibleMessages(s)
        var d = header(s, total: visible.count)
        d["permissionMode"] = s.permissionMode.rawValue
        d["messages"] = fit(visible, range: max(0, visible.count - Self.snapshotCount)..<visible.count).items
        return (d, baseline(s, visible))
    }

    /// nil when nothing changed since `w`.
    private func update(_ s: Session, since w: WatchState, channel c: RemoteChannels.Channel) -> [String: Any]? {
        let visible = visibleMessages(s)
        var reset = visible.count < w.ids.count
        if !reset {
            for i in 0..<w.ids.count where visible[i].id != w.ids[i] {
                reset = true
                break
            }
        }
        var changed: [Int] = []
        let next = baseline(s, visible)
        if !reset {
            for i in 0..<visible.count where i >= w.fingerprints.count || next.fingerprints[i] != w.fingerprints[i] {
                changed.append(i)
            }
            if changed.count > Self.snapshotCount { reset = true }
        }
        guard reset || !changed.isEmpty || next.meta != w.meta else { return nil }
        c.watch = next
        var d = header(s, total: visible.count)
        if reset {
            d["reset"] = true
            d["messages"] = fit(visible, range: max(0, visible.count - Self.snapshotCount)..<visible.count).items
        } else if !changed.isEmpty {
            // Changed messages are contiguous in practice (the tail); send from the first one, as many as fit.
            let first = changed[0]
            let fitted = fit(visible, range: first..<visible.count)
            if fitted.from > first {
                d["reset"] = true
            }
            d["messages"] = fitted.items
        }
        return d
    }
}
