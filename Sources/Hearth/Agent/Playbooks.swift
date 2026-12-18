import Foundation

/// A short guide for one kind of work, kept as a Markdown file the user can edit:
///
///     # name
///     > When to use it, in one line.
///     …the guide…
///
/// The playbooks that match a session (its folder and what the user asks) are put in the system prompt; the
/// others are listed there by name and the model can read them with `read_playbook`. Small local models follow
/// a concrete written procedure far better than they invent one, and guides written by a person help where
/// guides written by the model itself do not.
struct Playbook: Equatable {
    var name: String
    var summary: String
    var body: String
}

enum Playbooks {
    static var folder: URL { URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".hearth/playbooks") }

    /// Playbooks on disk. The built-in ones are written there the first time, and again one by one when missing,
    /// so a user's edits are never overwritten.
    static func all() -> [Playbook] {
        let fm = FileManager.default
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for (name, text) in builtIn {
            let url = folder.appendingPathComponent(name + ".md")
            if !fm.fileExists(atPath: url.path) { try? text.write(to: url, atomically: true, encoding: .utf8) }
        }
        let files = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return files.compactMap { url in
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
            return parse(text, fallbackName: url.deletingPathExtension().lastPathComponent)
        }
    }

    static func parse(_ text: String, fallbackName: String) -> Playbook? {
        var lines = text.components(separatedBy: "\n")
        var name = fallbackName
        var summary = ""
        if let first = lines.first, first.hasPrefix("# ") {
            name = String(first.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            lines.removeFirst()
        }
        while let l = lines.first, l.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        if let l = lines.first, l.hasPrefix(">") {
            summary = String(l.dropFirst()).trimmingCharacters(in: .whitespaces)
            lines.removeFirst()
        }
        let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : Playbook(name: name, summary: summary, body: body)
    }

    static func find(_ name: String) -> Playbook? {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return all().first { $0.name.lowercased() == wanted }
    }

    // MARK: Choosing

    /// Names of the playbooks that fit a request: at most one for the language of the folder or of the request,
    /// and at most two for the kind of work asked for.
    static func pick(prompt: String, workingDirectory: URL) -> [String] {
        let text = " " + prompt.lowercased() + " "
        func mentions(_ words: [String]) -> Bool { words.contains { text.contains($0) } }
        var out: [String] = []

        let files = projectFiles(workingDirectory)
        let exts = Set(files.map { ($0 as NSString).pathExtension.lowercased() })
        let names = Set(files.map { ($0 as NSString).lastPathComponent })
        let language: String? =
            names.contains("go.mod") || mentions([" go ", "golang", ".go ", " go."]) ? "go"
            : names.contains("Cargo.toml") || mentions(["rust", "cargo", ".rs "]) ? "rust"
            : names.contains("package.json") || names.contains("tsconfig.json") || mentions(["typescript", "javascript", " ts ", " js ", "react", "vue", "svelte", "node", "html", "css", "web app", "frontend"]) ? "web"
            : !exts.isDisjoint(with: ["c", "h", "s", "asm"]) || mentions([" c ", " c,", "assembly", " asm", "arm64", "x86"]) ? "c"
            : exts.contains("py") || names.contains("pyproject.toml") || mentions(["python", ".py ", "script"]) ? "python"
            : exts.contains("go") ? "go" : exts.contains("rs") ? "rust" : !exts.isDisjoint(with: ["ts", "tsx", "js", "jsx"]) ? "web" : nil
        if let language { out.append(language) }

        var kinds: [String] = []
        if mentions([" bug", "bugs", " fix ", "fix the", "failing", "fails", "crash", "broken", "debug", "does not work", "doesn't work", "not working"]) { kinds.append("debugging") }
        if mentions(["architecture", "architect", "design doc", "system design", "design a ", "design the ", "trade-off", "tradeoff"]) { kinds.append("design") }
        if mentions(["brainstorm", "ideas for", "give me ideas", "options for", "ways to "]) { kinds.append("brainstorm") }
        if mentions(["presentation", "slides", "slide deck", " deck", "powerpoint", "pptx", "keynote"]) { kinds.append("presentation") }
        if mentions([".csv", " csv", "dataset", "data analysis", "analyse the", "analyze the", "log file", "statistics", "chart", " plot"]) { kinds.append("data") }
        // Writing help only when no code is involved: a coding request also says "specification" and "summary".
        if language == nil, mentions(["report", "write up", "write-up", "memo", "email", "letter", "documentation", "summarise", "summarize", "draft a", "draft the"]) { kinds.append("writing") }
        out += kinds.prefix(2)
        let known = Set(all().map(\.name))
        return out.filter { known.contains($0) }
    }

    /// File names at the top of a folder and one level below (enough to tell what kind of project it is).
    private static func projectFiles(_ dir: URL) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        let top = ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).prefix(300)
        for name in top where !name.hasPrefix(".") {
            out.append(name)
            var isDir: ObjCBool = false
            let sub = dir.appendingPathComponent(name)
            if ["src", "cmd", "pkg", "lib", "app", "internal", "include", "tests"].contains(name),
               fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue {
                out += ((try? fm.contentsOfDirectory(atPath: sub.path)) ?? []).prefix(200).map { name + "/" + $0 }
            }
        }
        return out
    }

    /// The part of the system prompt about playbooks: their names only, the same for every session, so that the
    /// system prompt stays identical from one session to the next and the server's cache of it keeps serving.
    static func promptSection(canRead: Bool) -> String {
        let books = all()
        guard !books.isEmpty else { return "" }
        var p = "\n\n# Playbooks\nProcedures written for this setup. When one is given to you with a request, follow it."
        if canRead {
            p += " You can read any of these with read_playbook before starting work it covers:"
            for b in books { p += "\n- \(b.name): \(b.summary)" }
        }
        return p
    }

    /// The playbooks chosen for a request, as text added to that request.
    static func note(for names: [String]) -> String? {
        let books = all()
        let chosen = names.compactMap { name in books.first { $0.name == name } }
        guard !chosen.isEmpty else { return nil }
        return "[Playbooks for this request, from the app. Follow them.]\n\n" + chosen.map { "## \($0.name)\n\($0.body)" }.joined(separator: "\n\n")
    }

    // MARK: Built-in

    static let builtIn: [(String, String)] = [
        ("debugging", """
        # debugging
        > Something fails or gives a wrong result: finding the cause before changing code.

        1. Reproduce it with the smallest command you can, and read the whole error, first line to last.
        2. Look at the real input and the real output (print with repr, hexdump, a debugger), not at what you assume they are.
        3. Write one sentence: "It fails because …". If you cannot, read the code path or the specification again; do not edit yet.
        4. Make one change that follows from that sentence. Run the same command again.
        5. If two fixes in a row do not work, your picture of the problem is wrong: go back to step 2 with a smaller case.
        Never make a failing test pass by weakening the test, deleting it, or special-casing its input.
        When it works, run everything else once: a fix often breaks a neighbour.
        """),
        ("go", """
        # go
        > Go code: writing, building, testing, concurrency.

        - Anything longer than about 150 lines: do NOT design it all in your head first. Your first write creates the file with the types, every function signature and `panic("not implemented")` bodies, and it must build. Then fill in one function or one small group at a time with edit_file, running `go build ./...` after each and the tests as soon as they can run. Settle each detail when you reach it, by re-reading that part of the specification.
        - Check after every change: `go build ./... && go vet ./... && go test ./...`. Use `go test -race ./...` whenever goroutines, mutexes or channels are involved.
        - This Mac works offline: standard library only unless the module is already vendored or in the module cache (`GOFLAGS=-mod=mod GOPROXY=off go build ./...` tells you).
        - Errors are values: return them, wrap with `fmt.Errorf("doing x: %w", err)`, compare with `errors.Is` / `errors.As`. A library does not panic on bad input.
        - Concurrency: protect every shared field with one mutex and say so in a comment; never call a callback or send on a channel while holding a lock; copy slices and maps before returning them from under a lock.
        - Time: take a clock (`func() time.Time`) as a parameter where behaviour depends on time, so tests do not sleep.
        - Tests are table-driven, one behaviour per case, with the input in the failure message.
        - Format with `gofmt -l .` (it must print nothing). Exported names have a doc comment that starts with the name.
        """),
        ("rust", """
        # rust
        > Rust code: writing, building, testing, working with the borrow checker.

        - Anything longer than about 150 lines: do NOT design it all in your head first. Your first write creates the file with the types, every function signature and `todo!()` bodies, and it must compile. Then fill in one function or one small group at a time with edit_file, running `cargo build --offline` after each and the tests as soon as they can run. Settle each detail when you reach it, by re-reading that part of the specification.
        - Check after every change: `cargo build --offline` then `cargo test --offline`. This Mac works offline: no new crates; `cargo tree --offline` shows what is available.
        - Read the FIRST compiler error only, fix it, build again. Later errors are often consequences.
        - Borrowing: take `&str` and `&[T]` in parameters, return owned values (`String`, `Vec<T>`). When the borrow checker blocks you, clone at the boundary first and make it correct; optimise after the tests pass.
        - Errors: one `enum` per library with a variant per failure, `impl std::fmt::Display` and `std::error::Error`, functions return `Result<T, ThatError>`. No `unwrap()` or `expect()` on input that can be wrong; no `unsafe` unless asked.
        - Parsing: work on `char_indices()` or bytes with an explicit position, keep line and column as you go, and test the error positions.
        - Integers: use `checked_add` / `checked_mul` or `parse` errors for overflow; never `as` to a narrower type on untrusted values.
        - Tests: unit tests in `#[cfg(test)] mod tests`, integration tests in `tests/`. Format with `rustfmt` (`cargo fmt` if present).
        """),
        ("c", """
        # c
        > C and assembly: memory safety, build flags, the ARM64 calling convention of this Mac.

        - Anything longer than about 150 lines: do NOT design it all in your head first. Write the header and a source file with every function as a stub that compiles, then fill in one function at a time with edit_file, compiling after each and running the tests as soon as they can run.
        - Build while developing with `clang -std=c11 -Wall -Wextra -g -fsanitize=address,undefined` and treat every warning as a bug. Leak detection is not part of the sanitizer on this Mac: use `leaks --atExit -- ./program`.
        - Every `malloc`/`realloc` result is checked. `p = realloc(p, n)` loses the block on failure: use a temporary. After `realloc`, every older pointer into the block is dead.
        - Sizes and indexes are `size_t`; do not compare signed with unsigned; check `a + b` and `a * b` for overflow before allocating.
        - A string buffer of capacity n holds n-1 characters plus the NUL; write the NUL after every edit. `memmove`, not `memcpy`, when ranges can overlap.
        - A `va_list` can be walked once: `va_copy` before a second pass (for example measuring with `vsnprintf` then writing).
        - Each function documents who frees what. On an error path, free what this function allocated and leave the caller's data unchanged.
        - Assembly: this machine is ARM64 (AArch64). Assemble with clang (`clang -c file.s`); nasm is not installed. Apple ABI: arguments in x0-x7, result in x0, x18 is reserved, x19-x28 callee-saved, stack 16-byte aligned, C symbols start with an underscore (`_main`). x86-64 code runs only through `arch -x86_64` if Rosetta is installed.
        """),
        ("web", """
        # web
        > TypeScript, JavaScript, HTML and CSS, web frameworks.

        - Anything longer than about 150 lines: do NOT design it all in your head first. Write the structure first (types, component and function signatures with empty bodies, the HTML skeleton), check that it type-checks or loads, then fill in one part at a time with edit_file, checking after each.
        - This Mac works offline: no `npm install`, no CDN links, no web fonts. Look in `node_modules` and `package.json` for what is already there before choosing a library; otherwise use the platform (DOM, fetch, CSS grid, ES modules).
        - A page meant to be opened by the user is ONE self-contained HTML file: CSS in `<style>`, JavaScript in `<script type="module">`, images inline (SVG or data URIs).
        - Type-check with `tsc --noEmit` (TypeScript 5.8 is installed); run tests with `node --test` or `bun test`; check a plain script with `node --check file.js`.
        - TypeScript: `strict` on, no `any` (use `unknown` and narrow), discriminated unions for states, exhaustive `switch` with a `never` check.
        - State what the component receives and emits before writing it. Keep data fetching, state and rendering in separate functions.
        - Accessibility is part of done: real `<button>` and `<label>` elements, keyboard reachable, visible focus, text contrast.
        - With a framework already in the project, follow its conventions and existing files rather than introducing another pattern.
        """),
        ("python", """
        # python
        > Python scripts and packages on this Mac.

        - Anything longer than about 150 lines: do NOT design it all in your head first. Your first write creates the module with the classes, every function signature, docstrings and `raise NotImplementedError` bodies. Then fill in one function or one small group at a time with edit_file, running the tests after each. Settle each detail when you reach it, by re-reading that part of the specification.
        - Python 3.12. Installed and usable offline: numpy, matplotlib, openpyxl, python-pptx, reportlab, pytest. NOT installed: pandas, requests, python-docx. No `pip install`: this Mac works offline, so use the standard library (csv, json, sqlite3, statistics, decimal, datetime, pathlib, argparse, re, subprocess, unittest).
        - Check after every change: `python3 -m py_compile file.py`, then the tests (`python3 -m pytest -q`, or `python3 -m unittest discover -s tests`).
        - Money and exact decimals use `decimal.Decimal` built from strings, never `float`. Round once, at the end, with an explicit rounding mode.
        - Dates: `datetime` with explicit time zones (`datetime.timezone.utc`, `zoneinfo`); say which side of a range is included.
        - Validate inputs at the edge and raise the specific exception the specification names (`ValueError`, a custom class). Test the error cases too.
        - No mutable default arguments; copy what the caller passes in if you keep it.
        - A command-line tool uses argparse, prints results on stdout and errors on stderr, and exits non-zero on failure.
        """),
        ("design", """
        # design
        > Architecture and technical design: choosing a structure and writing it down.

        Write the result to a file (`design.md` unless told otherwise) with these parts, in this order:
        1. **Problem and constraints**: what must be true when this is done; numbers where they exist (load, size, latency, memory, team, deadline). List the assumptions you had to make, clearly marked.
        2. **Options**: two or three genuinely different approaches, each in three lines, then one table comparing them on the constraints from part 1.
        3. **Decision**: the chosen option and the two reasons that decided it; what would make you change your mind.
        4. **Structure**: the components, what each one owns, and the interfaces between them (function or message signatures). One diagram, in Mermaid or plain text.
        5. **Data and failure**: what is stored where, what happens when each component fails or is slow, how it is observed.
        6. **Plan**: the first three increments, each one shippable and testable on its own; the riskiest part first.
        Ask the user at most three questions, and only for facts that change the decision; otherwise state the assumption and go on.
        """),
        ("brainstorm", """
        # brainstorm
        > Generating and sorting ideas, options or approaches.

        1. Restate the goal and the criteria that matter in two lines; if the user gave none, propose three and say they are yours.
        2. Diverge: at least ten ideas that differ in kind, not in detail. Cover different axes on purpose (cheap/expensive, now/later, technical/organisational, conventional/odd). No judging in this step.
        3. Group them into three to five families and name each family.
        4. Converge: a table of the best six against the criteria, with a one-line reason per score.
        5. Recommend three: for each, the first small experiment that would show whether it works, and what could kill it.
        Say which statements are facts you were given and which are your guesses. Do not pad: an idea that only restates another one is removed.
        """),
        ("presentation", """
        # presentation
        > Slides and decks: a self-contained HTML deck, or a PowerPoint file.

        1. Outline first, as a list: for each slide a title that states its message as a sentence, and one line on what it shows. Eight to twelve slides unless told otherwise; one message per slide.
        2. Then build it.
           - Default: ONE self-contained HTML file (no external files, fonts or scripts; this Mac works offline). Each slide is a `<section>` sized 16:9; left/right arrow keys and click move between slides; a print style sheet puts one slide per page so the user can save it as PDF. Large type (at least 28 px body), at most about thirty words per slide, charts and diagrams as inline SVG.
           - When a .pptx is asked for: write a Python script with python-pptx (installed) that creates it, run it, and keep the script next to the file.
        3. Put what the speaker should say in notes (a hidden `<aside>` per slide, or the notes field in PowerPoint), not on the slide.
        4. Finish by giving the path of the file and the outline, so the user can ask for changes slide by slide.
        """),
        ("data", """
        # data
        > Analysing CSV files, logs and other data; producing figures and charts.

        1. Look before you compute: number of rows, the columns, a few lines from the start, the middle and the end, the distinct values of each categorical column, empty and odd values, duplicates. Write down what you found.
        2. Read the rules you were given again and turn each one into a line of code and a line of comment.
        3. Write a script file that does the whole analysis from the raw files (never edit the data files); use the csv, json, statistics and decimal modules, or numpy. pandas is not installed.
        4. Make the script print its own checks: rows read, rows dropped and why, totals before and after each filter. A number you cannot explain is a bug.
        5. Money uses Decimal and is rounded once at the end. Dates are parsed with the format stated, never guessed.
        6. Charts: matplotlib, saved as PNG next to the script, with a title, axis labels and units.
        7. Report the answers together with the rules and assumptions used, and the name of the script that reproduces them.
        """),
        ("writing", """
        # writing
        > Reports, specifications, notes, emails and other documents.

        - Before writing: who reads it, and what should they know or do afterwards? Put the answer to that in the first two sentences of the document.
        - Outline, then write. Plain words, short sentences, one idea per paragraph, the conclusion before the reasons. Tables for comparisons, numbered lists for steps.
        - Separate what you were given (facts, files, figures) from what you concluded or assumed, and say which is which. This Mac works offline: nothing can be looked up, so do not present anything from memory as checked, and never invent a reference, a figure or a quotation.
        - Take numbers from the source files by reading them, and say which file.
        - Save the result as a Markdown file unless another format is asked for. A PDF can be made with reportlab; python-docx is not installed.
        - Read it once as the reader: remove what they do not need, and check every name, date and figure against the source.
        """),
    ]
}

/// Lets the model read a playbook that was not put in its prompt.
struct ReadPlaybookTool: AgentTool {
    let name = "read_playbook"
    let summary = "Read one of the playbooks listed in your instructions (a written procedure for a kind of work) before starting work it covers."
    let risk = ToolRisk.read
    let group = ToolGroup.tasks
    var parameters: JSONValue {
        ["type": "object", "properties": ["name": ["type": "string", "description": "Name of the playbook, as listed."]], "required": ["name"]]
    }
    func preview(_ args: JSONValue) -> String { "Read playbook “\(args.string("name") ?? "")”" }
    func label(_ args: JSONValue) -> String? { nil }
    func effectiveRisk(_ args: JSONValue, _ ctx: ToolContext) -> ToolRisk { .read }
    func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
        guard let wanted = args.string("name"), let book = Playbooks.find(wanted) else {
            throw ToolError("No such playbook. Available: \(Playbooks.all().map(\.name).joined(separator: ", ")).")
        }
        return ToolOutput("# \(book.name)\n\(book.body)")
    }
}
