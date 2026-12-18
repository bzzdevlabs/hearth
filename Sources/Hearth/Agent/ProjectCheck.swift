import Foundation

/// The command that tells whether the work in a folder still builds and passes its tests.
///
/// The app runs it when the model says it is done after changing files (see the main loop): a small model
/// often stops one compile error or one failing test short of done, and the exact failure fed back to it is
/// the cheapest correction there is.
enum ProjectCheck {
    /// `changed` holds the files written in this run, as absolute paths. Returns nil when nothing sensible can be run.
    static func command(in dir: URL, changed: [String]) -> String? {
        let fm = FileManager.default
        func has(_ name: String) -> Bool { fm.fileExists(atPath: dir.appendingPathComponent(name).path) }
        func text(_ name: String) -> String { (try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)) ?? "" }
        let exts = Set(changed.map { ($0 as NSString).pathExtension.lowercased() })

        if has("go.mod") {
            return "go build ./... && go vet ./... && go test ./... 2>&1 | tail -n 60"
        }
        if has("Cargo.toml") {
            return "cargo test --offline --quiet 2>&1 | tail -n 60"
        }
        if has("package.json") {
            let pkg = text("package.json")
            if pkg.contains("\"test\"") && !pkg.contains("no test specified") { return "npm test --silent 2>&1 | tail -n 60" }
            if has("tsconfig.json") { return "tsc --noEmit -p . 2>&1 | head -n 60" }
        } else if has("tsconfig.json") {
            return "tsc --noEmit -p . 2>&1 | head -n 60"
        }
        if has("Makefile") || has("makefile") {
            let mk = text("Makefile") + text("makefile")
            if mk.range(of: #"(?m)^test\s*:"#, options: .regularExpression) != nil { return "make test 2>&1 | tail -n 60" }
            if mk.range(of: #"(?m)^check\s*:"#, options: .regularExpression) != nil { return "make check 2>&1 | tail -n 60" }
        }
        if has("pyproject.toml") || has("tests") || hasPythonTests(dir) {
            if exts.contains("py") || has("pyproject.toml") {
                return has("tests")
                    ? "python3 -m unittest discover -s tests 2>&1 | tail -n 40"
                    : "python3 -m unittest discover 2>&1 | tail -n 40"
            }
        }

        // No project-wide check: at least make sure each changed file parses or compiles.
        var parts: [String] = []
        for path in changed.sorted() where fm.fileExists(atPath: path) {
            let q = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            switch (path as NSString).pathExtension.lowercased() {
            case "py": parts.append("python3 -m py_compile \(q)")
            case "js", "mjs", "cjs": parts.append("node --check \(q)")
            case "ts": parts.append("tsc --noEmit --skipLibCheck \(q)")
            case "c": parts.append("cc -std=c11 -Wall -Wextra -fsyntax-only \(q)")
            case "go": parts.append("gofmt -e -l \(q) >/dev/null")
            case "json": parts.append("python3 -m json.tool \(q) >/dev/null")
            case "sh", "zsh", "bash": parts.append("zsh -n \(q)")
            default: break
            }
            if parts.count >= 8 { break }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " && ")
    }

    private static func hasPythonTests(_ dir: URL) -> Bool {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasPrefix("test_") && $0.hasSuffix(".py") }
    }
}
