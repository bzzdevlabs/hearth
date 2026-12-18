import Foundation

/// One local MCP server, run as a child process and spoken to over stdio: JSON-RPC 2.0, one message per line.
///
/// Not an actor: the pipes call back on their own threads, in order, and the lines must be handled in that
/// order. A lock guards the state instead, and the async calls wait on continuations matched by request id,
/// so answers may arrive in any order. It needs nothing from the rest of the app but `JSONValue`.
final class MCPConnection: @unchecked Sendable {
    struct Tool: Equatable {
        let name: String
        let description: String
        let inputSchema: JSONValue
    }

    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static let protocolVersion = "2025-06-18"
    static let startTimeout: TimeInterval = 20
    static let callTimeout: TimeInterval = 120
    /// A line longer than this is not an MCP message we can use; the server is stopped rather than filling memory.
    static let maxLine = 32 * 1024 * 1024

    let name: String
    private let command: String
    private let args: [String]
    private let env: [String: String]
    private let clientVersion: String

    private let lock = NSLock()
    private var process: Process?
    private var stdin: FileHandle?
    private var buffer = Data()
    private var scanned = 0
    private var stderrTail = ""
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
    /// Requests cancelled before their continuation was stored (the cancel handler can run first).
    private var cancelledEarly: Set<Int> = []
    /// Why the server is gone; set once, after which every request fails at once with it.
    private var gone: String?
    private let writer = DispatchQueue(label: "hearth.mcp.write")

    /// Called once when the process ends for any reason other than `stop`, with a sentence saying why.
    var onExit: (@Sendable (String) -> Void)?

    init(name: String, command: String, args: [String], env: [String: String], clientVersion: String) {
        self.name = name
        self.command = command
        self.args = args
        self.env = env
        self.clientVersion = clientVersion
    }

    /// The last line the server wrote to stderr, for a status.
    var lastErrorLine: String {
        lock.withLock { stderrTail }.split(whereSeparator: \.isNewline).last.map(String.init) ?? ""
    }

    var isRunning: Bool { lock.withLock { gone == nil && process != nil } }

    // MARK: Life cycle

    /// Starts the process, does the handshake and lists the tools, all within `startTimeout`.
    /// On any failure the process is stopped and the error says why.
    func start() async throws -> [Tool] {
        try launch()
        let deadline = Date().addingTimeInterval(Self.startTimeout)
        func left() -> TimeInterval { max(0.5, deadline.timeIntervalSinceNow) }
        do {
            _ = try await request("initialize", [
                "protocolVersion": .string(Self.protocolVersion),
                "capabilities": .object([:]),
                "clientInfo": ["name": "Hearth", "version": .string(clientVersion)],
            ], timeout: left(), stopOnTimeout: false)
            notify("notifications/initialized")
            var tools: [Tool] = []
            var cursor: String?
            // A server that keeps handing out cursors would keep us here: 50 pages is far more than any real one.
            for _ in 0..<50 {
                let result = try await request("tools/list", cursor.map { ["cursor": .string($0)] } ?? [:], timeout: left(), stopOnTimeout: false)
                for t in result["tools"]?.arrayValue ?? [] {
                    guard let n = t.string("name"), !n.isEmpty else { continue }
                    tools.append(Tool(name: n, description: t.string("description") ?? "", inputSchema: t["inputSchema"] ?? .object([:])))
                }
                cursor = result.string("nextCursor")
                if cursor?.isEmpty ?? true { break }
            }
            return tools
        } catch {
            let why = (error as? Failure)?.message ?? error.localizedDescription
            stop(reason: why)
            throw Failure(why)
        }
    }

    /// Ends the process: stdin closed (the polite way, per the MCP spec), then SIGTERM, then SIGKILL after 2 s.
    /// Pending requests fail with `reason`.
    func stop(reason: String = "The MCP server was stopped.") {
        lock.lock()
        let p = process
        let input = stdin
        stdin = nil
        if gone == nil { gone = reason }
        let waiting = pending
        pending = [:]
        lock.unlock()
        for c in waiting.values { c.resume(throwing: Failure(reason)) }
        try? input?.close()
        guard let p, p.isRunning else { return }
        p.terminate()
        let pid = p.processIdentifier
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if p.isRunning { kill(pid, SIGKILL) }
        }
    }

    private func launch() throws {
        guard !command.isEmpty else { throw Failure("The server has no command to run.") }
        let p = Process()
        // Through a login shell, like run_command, so the PATH set in the user's profile finds python3, node,
        // npx or uvx. `exec` replaces the shell, so the server itself is the child that gets the signals.
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "exec \"$0\" \"$@\"", command] + args
        var environment = ProcessInfo.processInfo.environment
        let current = (environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
        environment["PATH"] = (["/opt/homebrew/bin", "/usr/local/bin"].filter { !current.contains($0) } + current).joined(separator: ":")
        for (k, v) in env { environment[k] = v }
        p.environment = environment
        p.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser

        let input = Pipe(), output = Pipe(), errors = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = errors
        // A write to a server that has died must fail, not kill the app with SIGPIPE.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        output.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.received(d)
        }
        errors.fileHandleForReading.readabilityHandler = { [weak self] h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            self?.receivedError(d)
        }
        p.terminationHandler = { [weak self] p in
            let status = p.terminationStatus
            // Let the readers take what is left in the pipes, so the reason can quote the last error line.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { self?.exited(status) }
        }
        do {
            try p.run()
        } catch {
            throw Failure("Could not start \(command): \(error.localizedDescription)")
        }
        lock.withLock {
            process = p
            stdin = input.fileHandleForWriting
        }
        // Our copies of the child's ends: without closing them, end of file never comes.
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try? errors.fileHandleForWriting.close()
    }

    private func exited(_ status: Int32) {
        let lastLine = lastErrorLine
        let reason = "The MCP server \(name) stopped (exit status \(status))" + (lastLine.isEmpty ? "." : ": \(lastLine.prefix(300))")
        lock.lock()
        let unexpected = gone == nil
        if unexpected { gone = reason }
        let waiting = pending
        pending = [:]
        lock.unlock()
        for c in waiting.values { c.resume(throwing: Failure(reason)) }
        if unexpected { onExit?(reason) }
    }

    // MARK: Requests

    /// Sends a request and waits for its answer: the `result` object, or a `Failure` for an error, a timeout,
    /// the process ending, or `CancellationError` when the calling task is cancelled.
    /// A timeout stops the server when `stopOnTimeout`, so a stuck process does not stay behind.
    func request(_ method: String, _ params: [String: JSONValue], timeout: TimeInterval, stopOnTimeout: Bool = true) async throws -> JSONValue {
        let id: Int = lock.withLock { defer { nextID += 1 }; return nextID }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<JSONValue, Error>) in
                lock.lock()
                if let gone {
                    lock.unlock()
                    c.resume(throwing: Failure(gone))
                    return
                }
                if cancelledEarly.remove(id) != nil {
                    lock.unlock()
                    c.resume(throwing: CancellationError())
                    return
                }
                pending[id] = c
                lock.unlock()
                send(["jsonrpc": "2.0", "id": .number(Double(id)), "method": .string(method), "params": .object(params)])
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                    guard let self, let c = self.lock.withLock({ self.pending.removeValue(forKey: id) }) else { return }
                    let msg = "The MCP server \(self.name) did not answer \(method) within \(Int(timeout.rounded())) s"
                    if stopOnTimeout {
                        c.resume(throwing: Failure(msg + "; it was stopped and will start again on the next use."))
                        self.stop(reason: msg + ".")
                    } else {
                        c.resume(throwing: Failure(msg + "."))
                    }
                }
            }
        } onCancel: {
            let c: CheckedContinuation<JSONValue, Error>? = lock.withLock {
                if let c = pending.removeValue(forKey: id) { return c }
                cancelledEarly.insert(id)
                return nil
            }
            guard let c else { return }
            c.resume(throwing: CancellationError())
            notify("notifications/cancelled", ["requestId": .number(Double(id)), "reason": "Cancelled by the user."])
        }
    }

    /// Calls a tool and returns the raw `result` (content, isError…).
    func callTool(_ tool: String, arguments: JSONValue) async throws -> JSONValue {
        try await request("tools/call", ["name": .string(tool), "arguments": arguments.objectValue.map { .object($0) } ?? .object([:])],
                          timeout: Self.callTimeout)
    }

    func notify(_ method: String, _ params: [String: JSONValue]? = nil) {
        var m: [String: JSONValue] = ["jsonrpc": "2.0", "method": .string(method)]
        if let params { m["params"] = .object(params) }
        send(m)
    }

    private func send(_ message: [String: JSONValue]) {
        guard var data = try? JSONSerialization.data(withJSONObject: JSONValue.object(message).any, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        guard let handle = lock.withLock({ stdin }) else { return }
        // Off the caller's thread: a server that does not read its input would otherwise block us on a full pipe.
        writer.async { try? handle.write(contentsOf: data) }
    }

    // MARK: Incoming

    private func received(_ d: Data) {
        var lines: [Data] = []
        var tooLong = false
        lock.withLock {
            buffer.append(d)
            var start = buffer.startIndex
            // Only the new bytes are searched, so a long message arriving in many pieces stays linear.
            var i = buffer.index(buffer.startIndex, offsetBy: scanned)
            while let nl = buffer[i...].firstIndex(of: 0x0A) {
                lines.append(buffer[start..<nl])
                start = buffer.index(after: nl)
                i = start
            }
            if start != buffer.startIndex { buffer = Data(buffer[start...]) }
            scanned = buffer.count
            if buffer.count > Self.maxLine {
                buffer = Data()
                scanned = 0
                tooLong = true
            }
        }
        for line in lines { handle(line) }
        if tooLong { stop(reason: "The MCP server \(name) sent a message over \(Self.maxLine / 1_048_576) MB; it was stopped.") }
    }

    private func receivedError(_ d: Data) {
        lock.withLock {
            stderrTail += String(decoding: d, as: UTF8.self)
            if stderrTail.count > 2000 { stderrTail = String(stderrTail.suffix(2000)) }
        }
    }

    private func handle(_ line: Data) {
        // Anything that is not a JSON object (a banner, a log line printed to stdout by mistake) is skipped.
        guard line.contains(where: { $0 == UInt8(ascii: "{") }),
              let obj = try? JSONSerialization.jsonObject(with: line), obj is [String: Any] else { return }
        let m = JSONValue(any: obj)
        let method = m.string("method")
        let id = m["id"]
        if let method {
            // A request from the server. We offer no client features; ping must be answered, the rest is refused.
            guard let id, id != .null else { return }  // a notification: nothing to do
            var reply: [String: JSONValue] = ["jsonrpc": "2.0", "id": id]
            if method == "ping" {
                reply["result"] = .object([:])
            } else {
                reply["error"] = ["code": -32601, "message": .string("Method not found: \(method)")]
            }
            send(reply)
            return
        }
        guard let n = id?.intValue, let c = lock.withLock({ pending.removeValue(forKey: n) }) else { return }
        if let e = m["error"] {
            let text = e.string("message") ?? e.jsonString()
            c.resume(throwing: Failure("The MCP server \(name) answered with an error: \(text)"))
        } else {
            c.resume(returning: m["result"] ?? .object([:]))
        }
    }
}
