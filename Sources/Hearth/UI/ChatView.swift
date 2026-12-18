import AppKit
import SwiftUI

/// Transcript + approvals + composer for one session.
struct ChatView: View {
    @Bindable var session: Session
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            if session.messages.isEmpty && session.live == nil {
                EmptyChatView(session: session)
            } else {
                TranscriptView(session: session)
            }
            VStack(spacing: 8) {
                if let error = session.errorText {
                    ErrorBanner(text: error) { session.errorText = nil }
                }
                ForEach(session.approvals) { approval in
                    ApprovalCard(approval: approval) { session.resolve(approval, $0) }
                }
                if !session.tasks.isEmpty { TodoCard(session: session) }
                ComposerView(session: session)
                folderRow
            }
            .frame(maxWidth: 780)
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

extension ChatView {
    /// Where the session works, under the prompt; a click changes the folder.
    fileprivate var folderRow: some View {
        HStack(spacing: 10) {
            Button { session.chooseWorkingFolder() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder")
                    Text(session.workingDirectory.path.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                        .lineLimit(1).truncationMode(.head)
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Working folder of this session. Click to choose another one.")
            Spacer(minLength: 0)
            Button { session.setShown(.files, !session.showArtifacts) } label: {
                Text(session.showArtifacts ? "Hide files" : "Show files")
            }
            .buttonStyle(.plain)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
    }
}

// MARK: - To-do list

/// The agent's plan for the current job, pinned above the prompt. Folds to one line.
private struct TodoCard: View {
    @Bindable var session: Session

    var body: some View {
        let tasks = session.tasks
        let done = tasks.filter { $0.status == .completed }.count
        let current = tasks.first { $0.status == .inProgress } ?? tasks.first { $0.status == .pending }
        let allDone = done == tasks.count
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button { session.todoCollapsed.toggle() } label: {
                    HStack(spacing: 8) {
                        ring(Double(done) / Double(max(tasks.count, 1)), complete: allDone)
                        Text(allDone ? "All \(tasks.count) steps done" : (current?.title ?? "To-do"))
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(done) of \(tasks.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(session.todoCollapsed ? -90 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(session.todoCollapsed ? "Show the to-do list" : "Fold the to-do list")
                if allDone && !session.isBusy {
                    Button { session.tasks = []; session.touch() } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            .frame(width: 18, height: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tertiary)
                    .help("Clear the finished list")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            if !session.todoCollapsed {
                Divider().padding(.horizontal, 12)
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(tasks) { task in row(task) }
                    }
                    .padding(.vertical, 4)
                }
                // Sized to its rows, up to about seven of them; longer lists scroll.
                .frame(height: min(CGFloat(tasks.count) * Self.rowHeight + 8, 7 * Self.rowHeight + 8))
            }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .padding(.horizontal, 8)
    }

    private static let rowHeight: CGFloat = 24

    private func ring(_ fraction: Double, complete: Bool) -> some View {
        ZStack {
            if complete {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.system(size: 14))
            } else {
                Circle().stroke(Color.primary.opacity(0.14), lineWidth: 2.5)
                Circle().trim(from: 0, to: max(fraction, 0.02))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
        }
        .frame(width: 14, height: 14)
    }

    private func row(_ task: TaskItem) -> some View {
        HStack(spacing: 8) {
            Group {
                switch task.status {
                case .completed: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .inProgress: Image(systemName: "circle.lefthalf.filled").foregroundStyle(Color.accentColor)
                case .pending: Image(systemName: "circle").foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 13))
            .frame(width: 14)
            Text(task.title)
                .font(.callout)
                .fontWeight(task.status == .inProgress ? .medium : .regular)
                .foregroundStyle(task.status == .completed ? .secondary : .primary)
                .strikethrough(task.status == .completed, color: .secondary)
                .lineLimit(1)
                .help(task.title)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: Self.rowHeight)
    }
}

// MARK: - Transcript

/// Lets rows tell the transcript that the user is expanding or collapsing something, so it stops
/// following the stream instead of pulling the row that was just clicked away from the pointer.
struct TranscriptExpandAction {
    var action: () -> Void = {}
    func callAsFunction() { action() }
}

private struct TranscriptExpandKey: EnvironmentKey {
    static let defaultValue = TranscriptExpandAction()
}

extension EnvironmentValues {
    var transcriptWillExpand: TranscriptExpandAction {
        get { self[TranscriptExpandKey.self] }
        set { self[TranscriptExpandKey.self] = newValue }
    }
}

/// Scroll state kept out of SwiftUI state, so watching the scroll position causes no re-render.
private final class FollowTracker {
    var following = true
    /// Until then, scroll changes come from our own `scrollTo` and are not the user's.
    var programmaticUntil = Date.distantPast
}

private struct TranscriptView: View {
    let session: Session
    @State private var tracker = FollowTracker()
    @State private var showJump = false

    private static let bottomID = "transcript-bottom"

    var body: some View {
        let all = session.messages
        let tailStart = session.isBusy ? TranscriptBuilder.openTailStart(all) : all.count
        let entries = TranscriptBuilder.build(all[..<tailStart])
        let tail = Array(all[tailStart...])
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(entries) { entry in
                        EntryRow(entry: entry, session: session).equatable()
                    }
                    LiveRow(session: session, tail: tail)
                    Color.clear.frame(height: 1).id(Self.bottomID)
                }
                .frame(maxWidth: 740, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.top, 20)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
                .background(ScrollWatch { change in update(change, proxy) })
            }
            .modifier(InitialBottomAnchor())
            .onAppear {
                tracker.following = true
                scrollToBottom(proxy)
                DispatchQueue.main.async { scrollToBottom(proxy) }
                if let after = Automation.value("--scroll-up-after").flatMap(Double.init), let first = entries.first?.id {
                    DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                        tracker.following = false
                        proxy.scrollTo(first, anchor: .top)
                    }
                }
            }
            .onChange(of: session.messages.count) {
                // The user sent a message: always go to the bottom and follow the reply.
                if session.messages.last?.role == .user {
                    tracker.following = true
                    if showJump { showJump = false }
                    scrollToBottom(proxy)
                }
            }
            .overlay(alignment: .bottom) {
                if showJump {
                    Button {
                        tracker.following = true
                        showJump = false
                        scrollToBottom(proxy)
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 13, weight: .semibold))
                            .frame(width: 32, height: 32)
                            .background(Circle().fill(Color(nsColor: .controlBackgroundColor)))
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.14)))
                            .shadow(color: .black.opacity(0.12), radius: 4, y: 1)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Jump to the latest message")
                    .padding(.bottom, 10)
                }
            }
            .environment(\.transcriptWillExpand, TranscriptExpandAction {
                // Expanding something while the reply streams: stop following, so the clicked row
                // stays under the pointer instead of being scrolled up by the stream.
                if session.isBusy { tracker.following = false }
            })
        }
        // Nothing of the transcript is drawn (or hit) outside its own frame, e.g. under the toolbar.
        .clipped()
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        tracker.programmaticUntil = Date().addingTimeInterval(0.25)
        proxy.scrollTo(Self.bottomID, anchor: .bottom)
    }

    /// Follow the bottom only while the user is there: a scroll by the user away from the bottom
    /// stops following, coming back to the bottom resumes it. Growth of the content (streaming)
    /// or a smaller viewport (composer, approval card) keeps the bottom in view only while following.
    private func update(_ c: ScrollWatch.Change, _ proxy: ScrollViewProxy) {
        let ours = Date() < tracker.programmaticUntil
        if c.distanceFromBottom <= 30 {
            tracker.following = true
        } else if c.userScrolling || (c.kind == .scrolled && !ours) {
            tracker.following = false
        } else if tracker.following, c.kind != .scrolled {
            // Content grew below, or the viewport shrank: keep the bottom in view, in the same
            // layout pass (no frame is drawn at the old position) and without animation.
            tracker.programmaticUntil = Date().addingTimeInterval(0.25)
            c.pinToBottom()
            return
        }
        let jump = c.distanceFromBottom > 60 && !tracker.following
        if jump != showJump { DispatchQueue.main.async { showJump = jump } }
    }
}

/// Watches the enclosing AppKit scroll view: where the visible area is relative to the bottom, and
/// whether a change comes from the user (live scrolling), from new content, or from a resize.
private struct ScrollWatch: NSViewRepresentable {
    struct Change {
        enum Kind { case scrolled, contentResized, viewportResized }
        var distanceFromBottom: CGFloat
        var userScrolling: Bool
        var kind: Kind
        var pinToBottom: () -> Void
    }

    let onChange: (Change) -> Void

    func makeNSView(context: Context) -> WatchView {
        let v = WatchView()
        v.onChange = onChange
        return v
    }

    func updateNSView(_ v: WatchView, context: Context) { v.onChange = onChange }

    final class WatchView: NSView {
        var onChange: ((Change) -> Void)?
        private weak var scrollView: NSScrollView?
        private var live = false
        private var lastDocHeight: CGFloat = -1
        private var lastClipHeight: CGFloat = -1

        // Never takes clicks.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let sv = enclosingScrollView, sv !== scrollView else { return }
            let nc = NotificationCenter.default
            nc.removeObserver(self)
            scrollView = sv
            sv.contentView.postsBoundsChangedNotifications = true
            sv.contentView.postsFrameChangedNotifications = true
            nc.addObserver(self, selector: #selector(changed), name: NSView.boundsDidChangeNotification, object: sv.contentView)
            nc.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification, object: sv.contentView)
            if let doc = sv.documentView {
                doc.postsFrameChangedNotifications = true
                nc.addObserver(self, selector: #selector(changed), name: NSView.frameDidChangeNotification, object: doc)
            }
            nc.addObserver(self, selector: #selector(liveStart), name: NSScrollView.willStartLiveScrollNotification, object: sv)
            nc.addObserver(self, selector: #selector(liveEnd), name: NSScrollView.didEndLiveScrollNotification, object: sv)
        }

        deinit { NotificationCenter.default.removeObserver(self) }

        @objc private func liveStart() { live = true; changed() }
        @objc private func liveEnd() { live = false; changed() }

        @objc private func changed() {
            guard let sv = scrollView, let doc = sv.documentView else { return }
            let clip = sv.contentView.bounds
            let docHeight = doc.frame.height
            let distance = doc.isFlipped ? docHeight - clip.maxY : clip.minY
            var kind = Change.Kind.scrolled
            if abs(docHeight - lastDocHeight) > 0.5 { kind = .contentResized }
            else if abs(clip.height - lastClipHeight) > 0.5 { kind = .viewportResized }
            lastDocHeight = docHeight
            lastClipHeight = clip.height
            onChange?(Change(distanceFromBottom: distance, userScrolling: live, kind: kind) { [weak self] in self?.pinToBottom() })
        }

        private var pinning = false

        /// Scroll the clip view so the end of the document is visible.
        func pinToBottom() {
            guard !pinning, let sv = scrollView, let doc = sv.documentView else { return }
            pinning = true
            defer { pinning = false }
            let clip = sv.contentView
            let maxY = max(0, doc.frame.height - clip.bounds.height)
            let y = doc.isFlipped ? maxY : 0
            if abs(clip.bounds.origin.y - y) > 0.5 {
                clip.scroll(to: NSPoint(x: clip.bounds.origin.x, y: y))
                sv.reflectScrolledClipView(clip)
            }
        }
    }
}

/// Start at the bottom. On macOS 15 and later only the initial position is anchored (anchoring
/// size changes too would move what the user is reading whenever the transcript grows).
private struct InitialBottomAnchor: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.defaultScrollAnchor(.bottom, for: .initialOffset)
        } else {
            content
        }
    }
}

private struct EntryRow: View, Equatable {
    let entry: TranscriptEntry
    let session: Session

    static func == (a: EntryRow, b: EntryRow) -> Bool { a.entry == b.entry }

    var body: some View {
        switch entry {
        case .user(let m): UserBubble(message: m)
        case .assistant(let m): AssistantText(message: m, session: session, streaming: false)
        case .steps(let g): StepsView(group: g, session: session, live: false)
        }
    }
}

/// The turn in progress: the steps of the current turn that already finished plus the message being
/// generated. Its own view so streaming re-renders only this row.
private struct LiveRow: View {
    let session: Session
    let tail: [ChatMessage]

    var body: some View {
        let live = session.live
        let entries = TranscriptBuilder.build(live.map { tail + [$0] } ?? tail)
        VStack(alignment: .leading, spacing: 18) {
            ForEach(entries) { entry in
                switch entry {
                case .user(let m): UserBubble(message: m)
                case .assistant(let m): AssistantText(message: m, session: session, streaming: m.id == live?.id)
                case .steps(let g): StepsView(group: g, session: session, live: true)
                }
            }
            if session.state == .running, showsStatus(live) {
                // Always says what is happening and for how long: reading the conversation, reasoning, writing
                // text, or writing a tool call (a long file used to look like a stall).
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.mini)
                        Text(phase(now: context.date))
                            .fontWeight(.medium)
                            .foregroundStyle(.primary.opacity(0.75))
                            .lineLimit(1)
                        Text(progress(now: context.date)).monospacedDigit().lineLimit(1)
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The status line is shown unless something more specific already shows progress
    /// (streaming reasoning or text, or a running step with its own spinner).
    private func showsStatus(_ live: ChatMessage?) -> Bool {
        guard let live else { return true }
        return !live.toolCalls.contains(where: { $0.status == .running || $0.status == .awaitingApproval })
    }

    /// Seconds without anything arriving, once the model had started to answer: it is writing a tool call.
    private func silence(now: Date) -> TimeInterval? {
        guard let last = session.liveLastDeltaAt, session.liveStartedAt != nil else { return nil }
        let quiet = now.timeIntervalSince(last)
        return quiet > 3 ? quiet : nil
    }

    private func phase(now: Date) -> String {
        if silence(now: now) != nil, session.liveToolChars == 0 { return "Writing the next step (a file or a command)…" }
        return session.statusText.isEmpty ? "Working…" : session.statusText
    }

    /// "· 1:23 · 2,950 tokens · 22 tok/s" for the request in progress; an estimate ("about …") while the model
    /// writes a tool call, which the server only sends once complete.
    private func progress(now: Date) -> String {
        var parts: [String] = []
        if let sent = session.liveRequestStartedAt {
            let s = max(0, Int(now.timeIntervalSince(sent)))
            parts.append(String(format: "%d:%02d", s / 60, s % 60))
        }
        if session.liveTokens > 8, let start = session.liveStartedAt {
            let until = session.liveLastDeltaAt ?? now
            let rate = Double(session.liveTokens) / max(until.timeIntervalSince(start), 0.2)
            if let quiet = silence(now: now) {
                parts.append("about \((session.liveTokens + Int(rate * quiet)).formatted()) tokens")
            } else {
                parts.append("about \(session.liveTokens.formatted()) tokens")
            }
            parts.append(String(format: "%.0f tok/s", rate))
        } else if let quiet = silence(now: now) {
            parts.append(String(format: "%d s on this step", Int(quiet)))
        }
        if session.liveToolChars > 400 {
            parts.append(session.liveToolChars >= 1000 ? String(format: "%.1fk characters", Double(session.liveToolChars) / 1000) : "\(session.liveToolChars) characters")
        }
        return parts.isEmpty ? "" : "· " + parts.joined(separator: " · ")
    }
}

// MARK: - Messages

private struct UserBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            VStack(alignment: .trailing, spacing: 6) {
                if !message.images.isEmpty { ImageStrip(images: message.images) }
                if let files = message.attachments, !files.isEmpty {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(files, id: \.self) { path in AttachmentChip(path: path) }
                    }
                }
                if !message.content.isEmpty {
                    Text(message.content)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.primary.opacity(0.06)))
                }
            }
        }
        .padding(.top, 4)
    }
}

/// A file or folder attached to a message; a click shows it in Finder.
struct AttachmentChip: View {
    let path: String
    var onRemove: (() -> Void)? = nil

    private var isFolder: Bool { path.hasSuffix("/") }
    private var name: String { ((isFolder ? String(path.dropLast()) : path) as NSString).lastPathComponent }

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: isFolder ? "folder" : ArtifactDetail.symbol(ext: (path as NSString).pathExtension.lowercased()))
                .foregroundStyle(isFolder ? Color.accentColor : Color.secondary)
            Text(name).lineLimit(1).truncationMode(.middle)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark").font(.system(size: 8, weight: .bold))
                        .frame(width: 14, height: 14).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tertiary)
                .help("Remove")
            }
        }
        .font(.callout)
        .padding(.leading, 8)
        .padding(.trailing, onRemove == nil ? 8 : 4)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
        .frame(maxWidth: 260, alignment: .trailing)
        .contentShape(Rectangle())
        .onTapGesture { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        .help(path)
    }
}

/// Reasoning line + rich text of one assistant message.
private struct AssistantText: View {
    let message: ChatMessage
    let session: Session
    let streaming: Bool

    var body: some View {
        let hasText = TranscriptBuilder.hasText(message)
        VStack(alignment: .leading, spacing: 8) {
            if !message.thinking.isEmpty {
                ReasoningLine(key: "r-" + message.id.uuidString, text: message.thinking,
                              active: streaming && !hasText && message.toolCalls.isEmpty, session: session)
            }
            if hasText {
                MarkdownView(message.content, streaming: streaming)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !streaming { MessageFooter(message: message) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MessageFooter: View {
    let message: ChatMessage
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message.content, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11.5))
                    .frame(width: 20, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(copied ? Color.green : Color.secondary)
            .help("Copy message")
            if let s = message.stats, s.outputTokens > 0 {
                Text(String(format: "%d tokens · %.0f tok/s · %.1f s", s.outputTokens, s.tokensPerSecond, s.totalSeconds))
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.tertiary)
    }
}

/// The model's reasoning as one muted line; expands to the full text.
private struct ReasoningLine: View {
    let key: String
    let text: String
    let active: Bool
    let session: Session
    @Environment(\.transcriptWillExpand) private var willExpand

    var body: some View {
        let expanded = session.expandedSteps.contains(key)
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if !expanded { willExpand() }
                session.expandedSteps.formSymmetricDifference([key])
            } label: {
                HStack(spacing: 6) {
                    if active {
                        Text("Thinking").foregroundStyle(.secondary)
                        if !expanded {
                            Text(tail).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                        }
                    } else {
                        Text(summary).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Spacer(minLength: 0)
                }
                .font(.callout)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Hide reasoning" : "Show reasoning")
            if expanded {
                Text(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.callout)
                    .lineSpacing(2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 12)
                    .overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.1)).frame(width: 2) }
            }
        }
    }

    /// Last words while it streams, so the line visibly moves.
    private var tail: String {
        String(text.suffix(160)).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
    }

    /// First sentence of the reasoning.
    private var summary: String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var end = t.endIndex
        if let nl = t.firstIndex(of: "\n") { end = nl }
        for mark in [". ", "? ", "! "] {
            if let r = t.range(of: mark), r.lowerBound < end { end = t.index(after: r.lowerBound) }
        }
        var first = String(t[..<end]).trimmingCharacters(in: .whitespaces)
        // "The user wants me to:" says nothing; show the start of what follows as well.
        if first.hasSuffix(":") || first.count < 24 {
            first = String(t.prefix(160)).replacingOccurrences(of: "\n", with: " ")
        }
        return first.isEmpty ? "Reasoning" : first
    }
}

// MARK: - Steps

/// Consecutive tool calls of a turn as one muted, expandable row. File writes and widgets stay
/// visible under it.
private struct StepsView: View {
    let group: StepGroup
    let session: Session
    let live: Bool
    @Environment(\.transcriptWillExpand) private var willExpand
    /// `--expand-steps` (automation): groups start expanded.
    private static let expandAll = Automation.flag("--expand-steps")

    var body: some View {
        let calls = group.calls
        let expanded = session.expandedSteps.contains(group.id) != Self.expandAll
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if !expanded { willExpand() }
                session.expandedSteps.formSymmetricDifference([group.id])
            } label: {
                summaryLine(calls, expanded: expanded)
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(group.parts) { part in
                        switch part {
                        case .thought(let id, let text):
                            ReasoningLine(key: id, text: text, active: false, session: session)
                                .padding(.vertical, 4)
                                .padding(.horizontal, 10)
                        case .call(let id, let call):
                            StepRow(key: "c-" + id, call: call, session: session)
                        }
                    }
                }
                .padding(.vertical, 4)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.025)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
            }

            outputs
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summaryLine(_ calls: [ToolCall], expanded: Bool) -> some View {
        let current = live ? calls.last(where: { $0.status == .running || $0.status == .awaitingApproval }) : nil
        let failed = calls.filter { $0.status == .failed }.count
        let denied = calls.filter { $0.status == .denied }.count
        let finished = calls.filter { $0.status != .running && $0.status != .awaitingApproval && $0.status != .pending }
        return HStack(spacing: 6) {
            if let current {
                if current.status == .awaitingApproval {
                    Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.caption)
                    Text("Waiting for approval: " + StepSummary.title(current)).lineLimit(1).truncationMode(.middle)
                } else {
                    ProgressView().controlSize(.mini)
                    Text(StepSummary.title(current)).lineLimit(1).truncationMode(.middle)
                }
                if !finished.isEmpty {
                    Text("· " + StepSummary.text(finished)).foregroundStyle(.tertiary).lineLimit(1)
                }
            } else {
                Text(calls.count == 1 ? StepSummary.title(calls[0]) : StepSummary.text(calls))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if failed > 0 {
                Label("\(failed) failed", systemImage: "xmark.circle.fill")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .fixedSize()
            }
            if denied > 0 {
                Label("\(denied) denied", systemImage: "nosign")
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .fixedSize()
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
            Spacer(minLength: 0)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .contentShape(Rectangle())
    }

    /// File chips (one per file, latest change) and widgets.
    @ViewBuilder private var outputs: some View {
        let items = outputItems
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(items, id: \.id) { item in
                    if let change = item.change {
                        FileChip(change: change, session: session)
                    } else if let widget = item.widget {
                        WidgetView(widget: widget, onPrompt: { session.draft = $0 },
                                   onOpen: { session.openArtifact("widget:" + item.id) })
                    }
                }
            }
        }
    }

    private struct Output { let id: String; var change: FileChange?; var widget: WidgetPayload? }

    private var outputItems: [Output] {
        var out: [Output] = []
        var byPath: [String: Int] = [:]
        for part in group.parts {
            guard case .call(let id, let call) = part else { continue }
            if let change = FileChange(call) {
                if let i = byPath[change.rawPath] {
                    var merged = change
                    merged.created = out[i].change?.created ?? change.created
                    if merged.isEdit, let prev = out[i].change {
                        merged.added += prev.added
                        merged.removed += prev.removed
                        merged.isEdit = prev.isEdit
                    }
                    out[i].change = merged
                } else {
                    byPath[change.rawPath] = out.count
                    out.append(Output(id: id, change: change))
                }
            } else if let w = call.widget {
                out.append(Output(id: id, widget: w))
            }
        }
        return out
    }
}

/// "Created notes.md +42" — opens the file in the artifacts pane.
private struct FileChip: View {
    let change: FileChange
    let session: Session

    var body: some View {
        Button {
            session.openArtifact(ArtifactIndex.id(forFile: change.rawPath, in: session))
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                Text(change.verb).foregroundStyle(.secondary)
                Text(change.fileName).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                if change.added > 0 { Text("+\(change.added)").foregroundStyle(.green).monospacedDigit() }
                if change.removed > 0 { Text("−\(change.removed)").foregroundStyle(.red).monospacedDigit() }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .font(.callout)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.09)))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("Open \(change.rawPath) in the side pane")
    }
}

/// One step inside an expanded group: status, name, duration; expands to arguments and result.
private struct StepRow: View {
    let key: String
    let call: ToolCall
    let session: Session
    @State private var fullResult = false

    var body: some View {
        let expanded = session.expandedSteps.contains(key)
        VStack(alignment: .leading, spacing: 0) {
            Button {
                session.expandedSteps.formSymmetricDifference([key])
            } label: {
                HStack(spacing: 8) {
                    status.frame(width: 16)
                    Text(StepSummary.title(call))
                        .foregroundStyle(call.status == .failed ? Color.red : Color.primary.opacity(0.85))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    if let d = call.duration, d >= 0.1 {
                        Text(StepSummary.duration(d)).font(.caption).monospacedDigit().foregroundStyle(.tertiary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.callout)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded { details }
        }
    }

    @ViewBuilder private var status: some View {
        switch call.status {
        case .pending: Image(systemName: "circle.dotted").foregroundStyle(.tertiary).font(.caption)
        case .awaitingApproval: Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.caption)
        case .running: ProgressView().controlSize(.mini)
        case .done:
            Image(systemName: ToolRegistry.find(call.name)?.group.symbol ?? "checkmark")
                .foregroundStyle(.secondary).font(.caption)
        case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.caption)
        case .denied: Image(systemName: "nosign").foregroundStyle(.orange).font(.caption)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(call.name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if call.status == .denied { Text("· denied").font(.caption).foregroundStyle(.orange) }
                if call.status == .failed { Text("· failed").font(.caption).foregroundStyle(.red) }
            }
            if call.label != nil, let p = call.preview {
                Text(p).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Text(call.arguments.jsonString(pretty: true).clipped(4000))
                .font(.system(size: 11.5, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
            if let result = call.result {
                Text("Result").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                // No nested vertical scroll view inside the transcript: long results are cut and
                // can be shown in full on demand.
                let shown = fullResult ? result.clipped(60_000) : Self.head(result)
                Text(shown)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(call.status == .failed ? Color.red : Color.primary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
                if shown.count < result.count || fullResult {
                    Button(fullResult ? "Show less" : "Show all \(FileChange.lines(result)) lines") { fullResult.toggle() }
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }
        .padding(.leading, 34)
        .padding(.trailing, 10)
        .padding(.bottom, 10)
    }

    /// First 14 lines / 1,500 characters.
    static func head(_ s: String) -> String {
        var count = 0
        var end = s.endIndex
        for i in s.indices where s[i] == "\n" {
            count += 1
            if count == 14 { end = i; break }
        }
        let cut = String(s[..<end])
        return cut.count > 1500 ? String(cut.prefix(1500)) : cut
    }
}

private struct ImageStrip: View {
    let images: [String]
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, b64 in
                if let img = ImageUtil.image(base64: b64) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 96, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}

// MARK: - Approval

struct ApprovalCard: View {
    let approval: PendingApproval
    let decide: (ApprovalDecision) -> Void
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(approval.agentLabel.map { "Subagent “\($0)” wants to:" } ?? "The agent wants to:")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(approval.preview)
                        .font(.callout.weight(.medium))
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
                Spacer()
                Text(riskLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(riskColor.opacity(0.15)))
                    .foregroundStyle(riskColor)
            }
            if showDetail {
                ScrollView {
                    Text(approval.detail.clipped(6000))
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            }
            HStack(spacing: 8) {
                Button(showDetail ? "Hide details" : "Details") { showDetail.toggle() }
                    .buttonStyle(.link).font(.caption)
                Spacer()
                Button("Deny") { decide(.deny) }
                    .keyboardShortcut(.cancelAction)
                Button("Always allow \(approval.toolName)") { decide(.allowAlways) }
                    .help("Allow this tool for the rest of this session")
                Button("Allow once") { decide(.allowOnce) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.35)))
    }

    private var riskLabel: String {
        switch approval.risk {
        case .safe: return "Safe"
        case .read: return "Reads files"
        case .write: return "Changes files"
        case .execute: return "Runs code"
        case .network: return "Uses the internet"
        case .browser: return "Uses the browser"
        }
    }

    private var riskColor: Color {
        switch approval.risk {
        case .execute: return .red
        case .write: return .orange
        default: return .blue
        }
    }
}

private struct ErrorBanner: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(text).font(.callout).textSelection(.enabled)
            Spacer()
            Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08)))
    }
}

// MARK: - Empty state

private struct EmptyChatView: View {
    let session: Session
    @Environment(\.openWindow) private var openWindow

    private let suggestions = [
        ("folder", "Summarise what is in my working folder"),
        ("globe", "Search the web for this week's top AI news and summarise it"),
        ("safari", "Open wikipedia.org in the browser and find the article about lighthouses"),
        ("chart.bar", "Show me a widget comparing the planets by diameter"),
    ]

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "flame")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.orange)
            Text("What should we work on?")
                .font(.title2.weight(.semibold))
            if ModelStore.shared.serverState != nil && ModelStore.shared.installed.isEmpty {
                VStack(spacing: 8) {
                    Text("No model is installed yet.").foregroundStyle(.secondary)
                    Button("Choose a model to download…") { openWindow(id: "models") }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(suggestions, id: \.1) { icon, text in
                        Button {
                            session.draft = text
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
                                Text(text)
                                Spacer()
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.04)))
                    }
                }
                .frame(maxWidth: 440)
            }
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
