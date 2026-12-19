import AppKit
import SwiftUI
import WebKit

/// Launch-argument automation, for scripted runs and for testing without screen-recording permission.
///
/// Put the options without a value last: macOS pairs up launch arguments, and a path left without
/// its option is taken for a document to open, which keeps the main window from appearing.
///
///   --prompt <text>        start a new session and send this message
///   --model <tag>          model for that session
///   --mode <readOnly|ask|acceptEdits|auto>
///   --effort <off|low|medium|high>
///   --workdir <path>
///   --project <name>       start the session in this project (its folder, model and settings; the options above still win)
///   --show <files,browser,tasks,environment> open panes in that session (without --prompt: in the selected session)
///   --tab <files|browser|tasks|environment>   pane shown in front
///   --open-file <path>     preview this file in the Files pane
///   --attach-file <path>   attach this file or folder to the first message (same path as the + button; repeatable)
///   --expand-tasks         show the rows of the Tasks pane expanded
///   --data-dir <path>      keep settings and sessions in this folder instead of Application Support (testing)
///   --update-check         look for a newer release at launch, whatever the settings say
///   --update-install       install a newer release without asking (testing only)
///   --update-no-reopen     after an update, do not open the new app (testing only)
///   --fake-version <v>     pretend the running app has this version (testing only)
///   --window-width <pt>    resize the main window to this width
///   --expand-steps         show the transcript's step groups expanded
///   --scroll-up-after <s>  scroll the transcript to its top s seconds after it appears
///   --approve-after <s>    answer permission prompts with “Allow once” after s seconds
///   --model-name <tag>     print the name Hearth shows for this model (with your renames) and exit, before any window opens
///   --open-models          open the Models window
///   --open-settings        open the Settings window
///   --pull <tag>           start a model download (same path as the Download button)
///   --remove <tag>         delete an installed model (same path as the Delete button)
///   --snapshot <basepath>  write each app window to <basepath>-<title>.png every --snapshot-every seconds (default 3)
///   --attach <image>       attach this image file to the first message (same path as the paperclip button)
///   --then <text>          follow-up message, sent to the same session once it is idle (repeatable)
///   --ctx <tokens>         context length for this launch only (not saved)
///   --max-steps <n>        step limit for this launch only (not saved)
///   --open-tools           open the tool picker of the composer
///   --settings-tab <general|permissions|models|projects|memory|plugins|account>
///   --report <path>        when every scripted session is idle, write a JSON report of what happened
///   --unload-when-done     then unload loaded models (same path as the Unload button)
///   --quit-when-done       then quit
///   --helper <model>       helper model for web digests, for this launch only
///   --openai-url <url>     OpenAI-compatible server for this launch only; its models are named openai://<id>
///   --mistral-url <url>    Mistral API base for this launch only (tests: a mock; https, or http to localhost only);
///                          Mistral models are named mistral://<id>; MISTRAL_API_KEY in the environment overrides the Keychain
///   --time-limit <s>       stop the scripted sessions after s seconds (the report then says timedOut)
///   --relay-url <url>      remote-control relay for this launch only (not saved)
///   --remote-link-file <path>  start signing in at launch and write the link (with host and code) to this file
///                          instead of opening the browser
///   --remote-pair-file <path>  once signed in and online, create a pairing and write its link to this file;
///                          remote control counts as on for this launch (not saved)
///   --remote-selftest      check the remote-control cryptography in-process, print the vectors and exit (before any window)
@MainActor
enum Automation {
    static func value(_ key: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: key), i + 1 < a.count else { return nil }
        return a[i + 1]
    }

    /// Handles --model-name. Called once at launch; exits the process when the option is present.
    static func printModelNameAndExit() {
        guard let tag = value("--model-name") else { return }
        print(ModelNames.display(tag))
        fflush(stdout)
        exit(0)
    }

    static func flag(_ key: String) -> Bool { CommandLine.arguments.contains(key) }

    static func run(openWindow: OpenWindowAction, openSettings: OpenSettingsAction) async {
        if flag("--open-models") { openWindow(id: "models") }
        if flag("--open-settings") { openSettings() }
        if let tag = value("--remove") { await ModelStore.shared.delete(tag) }
        if let tag = value("--pull") { ModelStore.shared.startPull(tag) }
        if let w = value("--window-width").flatMap(Double.init),
           let win = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 500 }) {
            var f = win.frame
            f.size.width = w
            win.setFrame(f, display: true)
        }

        let args = CommandLine.arguments
        func values(_ key: String) -> [String] {
            args.indices.filter { args[$0] == key && $0 + 1 < args.count }.map { args[$0 + 1] }
        }
        if let ctx = value("--ctx").flatMap(Int.init) { AppSettings.shared.ctxOverride = ctx }
        if let helper = value("--helper") { AppSettings.shared.helperOverride = helper }
        if let url = value("--openai-url") {
            AppSettings.shared.openAIOverride = url
            await ModelStore.shared.refresh()
        }
        if let n = value("--max-steps").flatMap(Int.init) { stepOverride = n }
        let prompts = values("--prompt")
        var followUps = values("--then")
        var images: [String] = values("--attach").compactMap { ImageUtil.base64JPEG(URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)) }
        var project: Project?
        if let name = value("--project") {
            guard let found = ProjectStore.shared.named(name) else {
                FileHandle.standardError.write(Data("No project named \"\(name)\"\n".utf8))
                exit(2)
            }
            project = found
        }
        var scripted: [Session] = []
        let startedAt = Date()
        func applyPanes(_ session: Session) {
            let show = value("--show") ?? ""
            for tab in WorkspaceTab.allCases where show.contains(tab.rawValue) { session.setShown(tab, true) }
            if show.contains("artifacts") { session.setShown(.files, true) }
            if let path = value("--open-file") {
                session.openArtifact(URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path)
            }
            if let tab = value("--tab").flatMap(WorkspaceTab.init(rawValue:)) { session.setShown(tab, true) }
        }
        let files = values("--attach-file").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        if prompts.isEmpty, let selected = SessionStore.shared.selected {
            applyPanes(selected)
            if !files.isEmpty { selected.attach(files) }
        }
        var attachments = files
        for prompt in prompts {
            let session = SessionStore.shared.newSession(in: project)
            scripted.append(session)
            if let m = value("--model") { session.model = m }
            if let m = value("--mode").flatMap(PermissionMode.init(rawValue:)) { session.permissionMode = m }
            if let e = value("--effort").flatMap(Effort.init(rawValue:)) { session.effort = e }
            if let w = value("--workdir") {
                let url = URL(fileURLWithPath: (w as NSString).expandingTildeInPath, isDirectory: true)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                session.workingDirectory = url
            }
            applyPanes(session)
            session.send(prompt, images: images, attachments: attachments)
            images = []
            attachments = []
        }
        if let first = SessionStore.shared.sessions.last(where: { $0.isBusy }), prompts.count > 1 {
            SessionStore.shared.selectedID = first.id
        }

        if let after = value("--approve-after").flatMap(Double.init) {
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    for s in SessionStore.shared.sessions {
                        guard let a = s.approvals.first else { continue }
                        try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                        s.resolve(a, .allowOnce)
                    }
                }
            }
        }

        var timedOut = false
        if let limit = value("--time-limit").flatMap(Double.init), !scripted.isEmpty {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000))
                guard scripted.contains(where: { $0.isBusy }) else { return }
                timedOut = true
                followUps = []
                for s in scripted { s.stop() }
            }
        }

        if !scripted.isEmpty, value("--report") != nil || !followUps.isEmpty || flag("--quit-when-done") || flag("--unload-when-done") {
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard scripted.allSatisfy({ !$0.isBusy }) else { continue }
                    if !followUps.isEmpty, let s = scripted.last {
                        s.send(followUps.removeFirst())
                        continue
                    }
                    var report: [String: Any] = ["wallSeconds": Date().timeIntervalSince(startedAt), "timedOut": timedOut,
                                                 "sessions": scripted.map(describe)]
                    if flag("--unload-when-done") {
                        let store = ModelStore.shared
                        await store.refreshRunning()
                        report["loadedBeforeUnload"] = store.running.map { ["name": $0.name, "bytes": $0.size] }
                        for m in store.running { await store.unload(m.name) }
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        await store.refreshRunning()
                        report["loadedAfterUnload"] = store.running.map(\.name)
                    }
                    if let path = value("--report"),
                       let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
                        try? data.write(to: URL(fileURLWithPath: path))
                    }
                    if flag("--quit-when-done") {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        NSApp.terminate(nil)
                    }
                    return
                }
            }
        }

        if let base = value("--snapshot") {
            let every = Double(value("--snapshot-every") ?? "3") ?? 3
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: UInt64(every * 1_000_000_000))
                    snapshotWindows(base: base)
                }
            }
        }
    }

    /// Step limit override for this launch (testing only).
    static var stepOverride: Int?

    /// What happened in a scripted session, for the --report file.
    static func describe(_ s: Session) -> [String: Any] {
        let assistant = s.messages.filter { $0.role == .assistant }
        let calls = assistant.flatMap(\.toolCalls)
        var byTool: [String: Int] = [:]
        for c in calls { byTool[c.name, default: 0] += 1 }
        let stats = assistant.compactMap(\.stats)
        let outTokens = stats.reduce(0) { $0 + $1.outputTokens }
        let evalSeconds = stats.reduce(0.0) { $0 + $1.evalSeconds }
        let users = s.messages.filter { $0.role == .user && !$0.hidden }
        var d: [String: Any] = [
            "title": s.title, "model": s.model, "effort": s.effort.rawValue, "mode": s.permissionMode.rawValue,
            "workingDirectory": s.workingDirectory.path, "project": s.project?.name ?? NSNull(),
            "plugins": PluginStore.shared.enabledIDs,
            "mcp": MCPManager.shared.report(for: s.id),
            "memory": { let c = MemoryStore.shared.counts(projectID: s.projectID); return ["project": c.project, "global": c.global] }(),
            "userMessages": users.count, "imagesSent": users.reduce(0) { $0 + $1.images.count },
            "modelTurns": assistant.count, "toolCalls": calls.count, "toolCallsByName": byTool,
            "steps": calls.map { ["tool": $0.name, "label": $0.label ?? $0.preview ?? "", "seconds": (($0.duration ?? 0) * 10).rounded() / 10,
                                  "resultChars": $0.result?.count ?? 0, "status": $0.status.rawValue] as [String: Any] },
            "toolCallsFailed": calls.filter { $0.status == .failed }.count,
            "toolCallsDenied": calls.filter { $0.status == .denied }.count,
            "toolSeconds": calls.compactMap(\.duration).reduce(0, +),
            "outputTokens": outTokens, "promptTokensTotal": stats.reduce(0) { $0 + $1.promptTokens },
            "promptTokensMax": stats.map(\.promptTokens).max() ?? 0,
            "evalSeconds": evalSeconds, "modelSeconds": stats.reduce(0.0) { $0 + $1.totalSeconds },
            "tokensPerSecond": evalSeconds > 0 ? Double(outTokens) / evalSeconds : 0,
            "contextTokens": s.contextTokens, "contextLimit": s.contextLimit,
            "compactedSummary": s.contextSummary ?? "", "contextStart": s.contextStart, "prunedToolResults": s.prunedIDs.count,
            "tasksDone": s.tasks.filter { $0.status == .completed }.count, "tasksTotal": s.tasks.count,
            "subagents": s.subagents.map { ["label": $0.label, "status": $0.status.rawValue, "steps": $0.steps, "toolCalls": $0.toolCalls, "tokens": $0.tokens] },
            "error": s.errorText ?? "",
            "finalAnswer": String((assistant.last?.content ?? "").prefix(3000)),
            "failedCalls": calls.filter { $0.status == .failed }.prefix(20).map { ["tool": $0.name, "result": String(($0.result ?? "").prefix(300))] },
        ]
        if let first = users.first?.createdAt { d["turnSeconds"] = s.updatedAt.timeIntervalSince(first) }
        return d
    }

    /// The app's own window as the window server composites it. CGWindowListCreateImage is no longer in
    /// the SDK headers, so it is looked up at run time; nil when it is gone or returns nothing.
    private static func windowServerPNG(_ window: NSWindow) -> Data? {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard window.windowNumber > 0,
              let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        // .null = the window's own bounds; 8 = only this window; 1 = no shadow or frame padding.
        guard let image = capture(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue(),
              image.width > 10, image.height > 10 else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// Write each visible window to a PNG: the app's own windows only, nothing else on screen.
    static func snapshotWindows(base: String) {
        var untitled = 0
        for window in NSApp.windows where window.isVisible && window.alphaValue > 0 && window.frame.width > 150 && window.frame.height > 100 {
            guard let view = window.contentView?.superview ?? window.contentView,
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            // The window server's picture of the window shows what is really on screen (materials and
            // layer-hosted content included, which the view-hierarchy render misses); use it when available.
            guard let data = windowServerPNG(window) ?? rep.representation(using: .png, properties: [:]) else { continue }
            var name = window.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: " ", with: "_")
            if name.isEmpty { untitled += 1; name = "panel\(untitled)" }
            try? data.write(to: URL(fileURLWithPath: "\(base)-\(name.prefix(24)).png"))

            // Web views draw out of process, so capture them separately.
            var webViews: [WKWebView] = []
            func collect(_ v: NSView) {
                if let w = v as? WKWebView { webViews.append(w) }
                v.subviews.forEach(collect)
            }
            collect(view)
            for (i, web) in webViews.enumerated() {
                web.takeSnapshot(with: nil) { image, _ in
                    guard let tiff = image?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                          let png = rep.representation(using: .png, properties: [:]) else { return }
                    try? png.write(to: URL(fileURLWithPath: "\(base)-web\(i).png"))
                }
            }
        }
    }
}
