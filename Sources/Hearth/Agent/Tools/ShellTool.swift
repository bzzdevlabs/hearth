import Foundation

/// Built-in shell tool: run_command.
enum ShellTools {
    static let all: [AgentTool] = [RunCommandTool()]
}

// MARK: - Process runner

/// Runs one command via posix_spawn in its own process group. No thread is blocked while waiting:
/// output is read with a dispatch read source, exit is observed with a process source.
private final class CommandRun {
    struct Outcome {
        var text: String
        var status: Int32
        var timedOut: Bool
        var cancelled: Bool
        var outputLimit: Bool
    }

    private let q = DispatchQueue(label: "hearth.run_command")
    private var pid: pid_t = 0
    private var rfd: Int32 = -1
    private var readClosed = false
    private var head = Data()
    private var tail = Data()
    private var totalBytes = 0
    private var finished = false
    private var reaped = false
    private var timedOut = false
    private var cancelled = false
    private var outputLimit = false
    private var status: Int32 = 0
    private var readSource: DispatchSourceRead?
    private var procSource: DispatchSourceProcess?
    private var timer: DispatchSourceTimer?
    private var cont: CheckedContinuation<Outcome, Never>?

    private let headCap = 24_000
    private let tailCap = 24_000
    private let hardLimit = 64 * 1024 * 1024

    func execute(command: String, cwd: String, env: [String: String], timeout: Int) async throws -> Outcome {
        try spawn(command: command, cwd: cwd, env: env)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Outcome, Never>) in
                q.async { self.setup(c, timeout: timeout) }
            }
        } onCancel: {
            q.async {
                self.cancelled = true
                self.killGroup()
            }
        }
    }

    private func spawn(command: String, cwd: String, env: [String: String]) throws {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { throw ToolError("Could not create a pipe to run the command.") }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[0], F_SETFL, O_NONBLOCK)

        var fa: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fa)
        defer { posix_spawn_file_actions_destroy(&fa) }
        posix_spawn_file_actions_adddup2(&fa, fds[1], 1)
        posix_spawn_file_actions_adddup2(&fa, fds[1], 2)
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addchdir_np(&fa, cwd)

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF))
        posix_spawnattr_setpgroup(&attr, 0)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attr, &mask)
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attr, &all)

        // Spelled out step by step: Swift 6.3 cannot infer the element type of the one-line form.
        let arguments: [String] = ["/bin/zsh", "-lc", command]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        var envp: [UnsafeMutablePointer<CChar>?] = env.map { strdup("\($0.key)=\($0.value)") }
        envp.append(nil)
        defer {
            for p in argv { free(p) }
            for p in envp { free(p) }
        }

        var newPid: pid_t = 0
        let rc = posix_spawn(&newPid, "/bin/zsh", &fa, &attr, argv, envp)
        close(fds[1])
        if rc != 0 {
            close(fds[0])
            let reason = String(cString: strerror(rc))
            throw ToolError("Could not start the shell: \(reason). Check that the working directory \(cwd) exists.")
        }
        pid = newPid
        rfd = fds[0]
    }

    /// Runs on `q`.
    private func setup(_ c: CheckedContinuation<Outcome, Never>, timeout: Int) {
        cont = c

        let rs = DispatchSource.makeReadSource(fileDescriptor: rfd, queue: q)
        let fd = rfd
        rs.setEventHandler { [weak self] in self?.onReadable() }
        rs.setCancelHandler { [weak self] in
            close(fd)
            self?.readClosed = true
        }
        readSource = rs
        rs.resume()

        let ps = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: q)
        ps.setEventHandler { [weak self] in self?.onExit() }
        procSource = ps
        ps.resume()

        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + .seconds(timeout))
        t.setEventHandler { [weak self] in
            guard let self, !self.finished else { return }
            self.timedOut = true
            self.killGroup()
        }
        timer = t
        t.resume()

        // The process may have exited before the source was armed.
        if cancelled { killGroup() }
        onExit()
    }

    /// Returns false on EOF.
    @discardableResult
    private func drain(limit: Int) -> Bool {
        guard !readClosed else { return false }
        var buf = [UInt8](repeating: 0, count: 65_536)
        var readThisRound = 0
        while readThisRound < limit {
            let n = read(rfd, &buf, buf.count)
            if n > 0 {
                append(buf, n)
                readThisRound += n
            } else if n == 0 {
                return false
            } else {
                break  // EAGAIN (nothing more right now) or error
            }
        }
        return true
    }

    private func append(_ buf: [UInt8], _ n: Int) {
        totalBytes += n
        var offset = 0
        if head.count < headCap {
            let take = min(n, headCap - head.count)
            head.append(contentsOf: buf[0..<take])
            offset = take
        }
        if offset < n {
            tail.append(contentsOf: buf[offset..<n])
            if tail.count > tailCap * 2 { tail = Data(tail.suffix(tailCap)) }
        }
        if totalBytes > hardLimit && !outputLimit {
            outputLimit = true
            killGroup()
        }
    }

    private func onReadable() {
        if !drain(limit: 1_000_000) {
            readSource?.cancel()
        }
    }

    private func onExit() {
        guard !finished, !reaped else { return }
        var st: Int32 = 0
        let r = waitpid(pid, &st, WNOHANG)
        guard r == pid else { return }
        reaped = true
        status = st
        finish()
    }

    private func killGroup() {
        guard !reaped else { return }
        let p = pid
        kill(-p, SIGTERM)
        q.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            // Kill stragglers in the group even if the leader already exited.
            _ = self
            kill(-p, SIGKILL)
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        drain(limit: 4_000_000)
        timer?.cancel()
        procSource?.cancel()
        readSource?.cancel()

        let tailKept = tail.suffix(tailCap)
        let omitted = totalBytes - head.count - tailKept.count
        var text = String(decoding: head, as: UTF8.self)
        if omitted > 0 { text += "\n[… \(omitted) bytes of output omitted …]\n" }
        text += String(decoding: tailKept, as: UTF8.self)
        text = CommandRun.stripANSI(text)
        cont?.resume(returning: Outcome(text: text, status: status, timedOut: timedOut, cancelled: cancelled, outputLimit: outputLimit))
        cont = nil
    }

    private static let ansi = try? NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]", options: [])
    static func stripANSI(_ s: String) -> String {
        guard s.contains("\u{1B}"), let re = ansi else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }
}

// MARK: - run_command

private struct RunCommandTool: AgentTool {
    let name = "run_command"
    let summary = "Run a shell command (zsh) in the working directory and return its exit code and output. Use for builds, tests, git, package managers and other CLI tools. Always give `description`."
    let risk = ToolRisk.execute
    let group = ToolGroup.shell
    var parameters: JSONValue {
        .schema([
            ("command", "string", "Shell command to run, e.g. `npm test` or `git status`. Must not wait for input."),
            ("description", "string", "What the command does, in 4 to 10 plain words, e.g. \"Run the unit tests\". Shown to the user as the name of this step."),
            ("timeout_seconds", "integer", "Kill the command after this many seconds. Default 120, max 600."),
        ], required: ["command"])
    }

    func label(_ args: JSONValue) -> String? {
        guard let d = args.string("description")?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty else { return nil }
        let line = d.components(separatedBy: "\n").first ?? d
        return line.count > 90 ? String(line.prefix(90)) + "…" : line
    }

    func preview(_ args: JSONValue) -> String {
        let cmd = (args.string("command") ?? "?").trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = cmd.components(separatedBy: "\n").first ?? cmd
        let multi = cmd.contains("\n") ? " …" : ""
        return "Run `\(firstLine.count > 120 ? String(firstLine.prefix(120)) + "…" : firstLine)\(multi)`"
    }

    /// The file a command writes with a here-document (`cat > file <<EOF`, `cat <<EOF > file`, `tee file <<EOF`), if any.
    static func heredocTarget(_ command: String) -> String? {
        let patterns = [#"\b(?:cat|tee)\b[^\n<]*?>>?\s*([^\s<>|;&]+)[^\n]*<<"#,
                        #"\bcat\s*<<-?\s*['"]?\w+['"]?\s*>>?\s*([^\s<>|;&]+)"#,
                        #"\btee\s+(?:-a\s+)?([^\s<>|;&]+)[^\n]*<<"#]
        for pattern in patterns {
            guard let re = try? NSRegularExpression(pattern: pattern),
                  let m = re.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
                  let r = Range(m.range(at: 1), in: command) else { continue }
            let target = String(command[r]).trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
            if target.hasPrefix("/dev/") || target.isEmpty { continue }
            return target
        }
        return nil
    }

    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        guard let command = args.string("command")?.trimmingCharacters(in: .whitespacesAndNewlines), !command.isEmpty else {
            throw ToolError("Missing required argument `command` (the shell command to run, e.g. \"ls -la\").")
        }
        let timeout = min(max(1, args.int("timeout_seconds") ?? args.int("timeout") ?? 120), 600)
        if command.count > 300, let target = Self.heredocTarget(command) {
            // Small models like to type whole files through the shell. It costs several times the output of an
            // edit, and the app can neither show nor check the change.
            throw ToolError("Writing a file through the shell is not accepted here: it costs far more output than the file tools. To create `\(target)` call write_file. To change part of an existing file call edit_file with only the lines that change (old_text and new_text).")
        }

        var env = ProcessInfo.processInfo.environment
        let extra = ["/opt/homebrew/bin", "/usr/local/bin"]
        let current = (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        let missing = extra.filter { !current.contains($0) }
        env["PATH"] = (missing + current).joined(separator: ":")
        if env["TERM"] == nil { env["TERM"] = "dumb" }
        env["NO_COLOR"] = "1"
        env["GIT_TERMINAL_PROMPT"] = "0"

        let outcome = try await CommandRun().execute(command: command, cwd: ctx.workingDirectory.path, env: env, timeout: timeout)

        let st = outcome.status
        var header: String
        if outcome.timedOut {
            header = "exit code: none. TIMED OUT after \(timeout)s; the command and its child processes were killed. Output so far is below. For long-running work use a larger timeout_seconds (max 600) or run it in the background with output redirected to a file."
        } else if outcome.cancelled {
            header = "exit code: none. Cancelled; the command and its child processes were killed."
        } else if outcome.outputLimit {
            header = "exit code: none. Killed because it produced more than 64 MB of output. Redirect or filter the output (e.g. `| head`, `> file`)."
        } else if st & 0x7f == 0 {
            header = "exit code: \((st >> 8) & 0xff)"
        } else {
            header = "exit code: none. Terminated by signal \(st & 0x7f)."
        }
        let body = outcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = body.isEmpty ? "\(header)\n(no output)" : "\(header)\noutput:\n\(body.clipped(16_000, note: "output truncated"))"
        // A failed command is still a readable result for the model, but the UI should not show a green check.
        let succeeded = !outcome.timedOut && !outcome.cancelled && !outcome.outputLimit && st == 0
        return ToolOutput(text, isError: !succeeded)
    }
}
