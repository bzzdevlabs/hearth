import AppKit
import SwiftUI

// MARK: - Highlighting

/// A file's text cut into lines, with the coloured stretches of each line.
struct SourceDocument: Sendable, Equatable {
    enum Kind: UInt8, Sendable { case comment, string, number, keyword, type, call, tag, attribute }

    struct Span: Sendable, Equatable {
        var start: Int      // character offset in the line
        var length: Int
        var kind: Kind
    }

    var lines: [String] = []
    var spans: [[Span]] = []

    /// Highlighting is skipped above this size; the text is then shown plain.
    static let highlightLimit = 300_000

    init(text: String, ext: String) {
        let chars = Array(text)
        var starts = [0]
        for (i, c) in chars.enumerated() where c.isNewline { starts.append(i + 1) }
        var textEnd = chars.count
        // No empty last line after a final newline.
        if starts.count > 1, starts.last == chars.count { starts.removeLast(); textEnd -= 1 }
        lines = starts.indices.map { k in
            let end = k + 1 < starts.count ? starts[k + 1] - 1 : textEnd
            return String(chars[starts[k]..<max(starts[k], end)])
        }
        spans = Array(repeating: [], count: lines.count)
        guard chars.count <= Self.highlightLimit, let language = Language.forExtension(ext) else { return }
        var line = 0
        for token in language.tokens(chars) {
            // Cut a token that runs over several lines into one stretch per line.
            var from = token.start
            let end = token.start + token.length
            while line + 1 < starts.count, starts[line + 1] <= from { line += 1 }
            var l = line
            while from < end, l < lines.count {
                let lineEnd = l + 1 < starts.count ? starts[l + 1] - 1 : chars.count
                let stop = min(end, lineEnd)
                if stop > from { spans[l].append(Span(start: from - starts[l], length: stop - from, kind: token.kind)) }
                from = lineEnd + 1
                l += 1
            }
        }
    }

    func attributed(_ index: Int) -> AttributedString {
        let line = lines[index]
        var out = AttributedString(line.isEmpty ? " " : line)
        guard !spans[index].isEmpty else { return out }
        let chars = out.characters
        for s in spans[index] {
            guard s.start >= 0, s.start + s.length <= chars.count else { continue }
            let a = chars.index(chars.startIndex, offsetBy: s.start)
            let b = chars.index(a, offsetBy: s.length)
            out[a..<b].foregroundColor = Self.color(s.kind)
        }
        return out
    }

    static func color(_ kind: Kind) -> Color {
        switch kind {
        case .comment: return Color(nsColor: .secondaryLabelColor)
        case .string: return Color(nsColor: .systemRed)
        case .number: return Color(nsColor: .systemOrange)
        case .keyword: return Color(nsColor: .systemPink)
        case .type: return Color(nsColor: .systemTeal)
        case .call: return Color(nsColor: .systemBlue)
        case .tag: return Color(nsColor: .systemPink)
        case .attribute: return Color(nsColor: .systemTeal)
        }
    }
}

/// Just enough of a language's lexical rules to colour comments, strings, numbers and keywords.
struct Language: Sendable {
    struct Token { var start: Int; var length: Int; var kind: SourceDocument.Kind }

    var lineComments: [[Character]] = []
    var blockComment: (open: [Character], close: [Character])?
    /// Quote characters that start a string ending on the same line.
    var quotes: Set<Character> = ["\""]
    /// Quote characters whose strings may run over several lines.
    var multilineQuotes: Set<Character> = []
    var tripleQuotes = false
    var keywords: Set<String> = []
    var caseInsensitiveKeywords = false
    var markup = false
    /// Colour capitalised names as types and names before "(" as calls.
    var names = true

    static func forExtension(_ ext: String) -> Language? {
        switch ext {
        case "swift":
            return Language(lineComments: [["/", "/"]], blockComment: (["/", "*"], ["*", "/"]), tripleQuotes: true, keywords: swift)
        case "js", "jsx", "mjs", "cjs", "ts", "tsx":
            return Language(lineComments: [["/", "/"]], blockComment: (["/", "*"], ["*", "/"]), quotes: ["\"", "'"], multilineQuotes: ["`"], keywords: javascript)
        case "py", "pyi":
            return Language(lineComments: [["#"]], quotes: ["\"", "'"], tripleQuotes: true, keywords: python)
        case "go":
            return Language(lineComments: [["/", "/"]], blockComment: (["/", "*"], ["*", "/"]), quotes: ["\""], multilineQuotes: ["`"], keywords: go)
        case "rs":
            return Language(lineComments: [["/", "/"]], blockComment: (["/", "*"], ["*", "/"]), keywords: rust)
        case "c", "h", "cc", "cpp", "cxx", "hpp", "m", "mm", "java", "kt", "kts", "cs", "dart", "scala", "php":
            return Language(lineComments: [["/", "/"]], blockComment: (["/", "*"], ["*", "/"]), quotes: ["\"", "'"], keywords: cFamily)
        case "sh", "zsh", "bash", "fish", "command":
            return Language(lineComments: [["#"]], quotes: ["\"", "'"], keywords: shell, names: false)
        case "rb":
            return Language(lineComments: [["#"]], quotes: ["\"", "'"], keywords: ruby)
        case "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "properties":
            return Language(lineComments: [["#"]], quotes: ["\"", "'"], keywords: ["true", "false", "null", "yes", "no", "on", "off"], names: false)
        case "json", "jsonl", "geojson":
            return Language(keywords: ["true", "false", "null"], names: false)
        case "css", "scss", "less":
            return Language(lineComments: ext == "css" ? [] : [["/", "/"]], blockComment: (["/", "*"], ["*", "/"]), quotes: ["\"", "'"], keywords: [], names: false)
        case "sql":
            return Language(lineComments: [["-", "-"]], blockComment: (["/", "*"], ["*", "/"]), quotes: ["'"], keywords: sql, caseInsensitiveKeywords: true, names: false)
        case "html", "htm", "xml", "svg", "plist", "xhtml", "vue":
            return Language(markup: true)
        case "lua":
            return Language(lineComments: [["-", "-"]], quotes: ["\"", "'"], keywords: ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if", "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"])
        default:
            return nil
        }
    }

    func tokens(_ c: [Character]) -> [Token] {
        markup ? markupTokens(c) : codeTokens(c)
    }

    private func matches(_ c: [Character], _ i: Int, _ pattern: [Character]) -> Bool {
        guard i + pattern.count <= c.count else { return false }
        for k in pattern.indices where c[i + k] != pattern[k] { return false }
        return true
    }

    private static func isNewline(_ ch: Character) -> Bool { ch.isNewline }
    private static func isWord(_ ch: Character) -> Bool { ch.isLetter || ch.isNumber || ch == "_" || ch == "$" }

    private func codeTokens(_ c: [Character]) -> [Token] {
        var out: [Token] = []
        let n = c.count
        var i = 0
        func emit(_ start: Int, _ end: Int, _ kind: SourceDocument.Kind) {
            if end > start { out.append(Token(start: start, length: end - start, kind: kind)) }
        }
        while i < n {
            let ch = c[i]
            if let lc = lineComments.first(where: { matches(c, i, $0) }) {
                var j = i + lc.count
                while j < n, !Self.isNewline(c[j]) { j += 1 }
                emit(i, j, .comment); i = j; continue
            }
            if let block = blockComment, matches(c, i, block.open) {
                var j = i + block.open.count
                while j < n, !matches(c, j, block.close) { j += 1 }
                j = min(n, j + block.close.count)
                emit(i, j, .comment); i = j; continue
            }
            if tripleQuotes, ch == "\"" || ch == "'", matches(c, i, [ch, ch, ch]) {
                var j = i + 3
                while j < n, !matches(c, j, [ch, ch, ch]) { j += c[j] == "\\" ? 2 : 1 }
                j = min(n, j + 3)
                emit(i, j, .string); i = j; continue
            }
            if quotes.contains(ch) || multilineQuotes.contains(ch) {
                let multi = multilineQuotes.contains(ch)
                var j = i + 1
                var closed = false
                while j < n {
                    if c[j] == "\\" { j += 2; continue }
                    if c[j] == ch { j += 1; closed = true; break }
                    if !multi, Self.isNewline(c[j]) { break }
                    j += 1
                }
                j = min(j, n)
                // An apostrophe that never closes on its line is not a string (a lifetime, a contraction in text).
                if closed || multi || ch == "\"" { emit(i, j, .string); i = j } else { i += 1 }
                continue
            }
            if ch.isNumber, ch.isASCII, i == 0 || !Self.isWord(c[i - 1]) {
                var j = i + 1
                while j < n, c[j].isASCII, c[j].isLetter || c[j].isNumber || c[j] == "." || c[j] == "_" { j += 1 }
                emit(i, j, .number); i = j; continue
            }
            if ch.isLetter || ch == "_" || ch == "@" || ch == "$" {
                var j = i + 1
                while j < n, Self.isWord(c[j]) { j += 1 }
                let word = String(c[i..<j])
                if keywords.contains(caseInsensitiveKeywords ? word.lowercased() : word) {
                    emit(i, j, .keyword)
                } else if ch == "@" {
                    emit(i, j, .attribute)
                } else if names {
                    if ch.isUppercase, word.count > 1 {
                        emit(i, j, .type)
                    } else if j < n, c[j] == "(" {
                        emit(i, j, .call)
                    }
                }
                i = j; continue
            }
            i += 1
        }
        return out
    }

    /// HTML and XML: comments, tag names, attribute names and attribute values.
    private func markupTokens(_ c: [Character]) -> [Token] {
        var out: [Token] = []
        let n = c.count
        var i = 0
        func emit(_ start: Int, _ end: Int, _ kind: SourceDocument.Kind) {
            if end > start { out.append(Token(start: start, length: end - start, kind: kind)) }
        }
        while i < n {
            if matches(c, i, ["<", "!", "-", "-"]) {
                var j = i + 4
                while j < n, !matches(c, j, ["-", "-", ">"]) { j += 1 }
                j = min(n, j + 3)
                emit(i, j, .comment); i = j; continue
            }
            guard c[i] == "<", i + 1 < n, c[i + 1].isLetter || c[i + 1] == "/" || c[i + 1] == "!" || c[i + 1] == "?" else { i += 1; continue }
            var j = i + 1
            if c[j] == "/" || c[j] == "!" || c[j] == "?" { j += 1 }
            let nameStart = j
            while j < n, Self.isWord(c[j]) || c[j] == "-" || c[j] == ":" { j += 1 }
            emit(nameStart, j, .tag)
            // Attributes up to the closing bracket.
            while j < n, c[j] != ">" {
                if c[j] == "\"" || c[j] == "'" {
                    let q = c[j]
                    var k = j + 1
                    while k < n, c[k] != q { k += 1 }
                    k = min(n, k + 1)
                    emit(j, k, .string); j = k
                } else if c[j].isLetter || c[j] == "_" || c[j] == ":" || c[j] == "@" {
                    var k = j + 1
                    while k < n, Self.isWord(c[k]) || c[k] == "-" || c[k] == ":" || c[k] == "." { k += 1 }
                    emit(j, k, .attribute); j = k
                } else {
                    j += 1
                }
            }
            i = j + 1
        }
        return out
    }

    // MARK: Keyword lists

    static let swift: Set<String> = ["actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue", "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "final", "for", "func", "guard", "if", "import", "in", "indirect", "init", "inout", "internal", "is", "lazy", "let", "mutating", "nil", "nonisolated", "open", "operator", "override", "private", "protocol", "public", "repeat", "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript", "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "weak", "where", "while"]
    static let javascript: Set<String> = ["abstract", "any", "as", "async", "await", "boolean", "break", "case", "catch", "class", "const", "continue", "debugger", "declare", "default", "delete", "do", "else", "enum", "export", "extends", "false", "finally", "for", "from", "function", "get", "if", "implements", "import", "in", "instanceof", "interface", "keyof", "let", "namespace", "never", "new", "null", "number", "of", "private", "protected", "public", "readonly", "return", "set", "static", "string", "super", "switch", "this", "throw", "true", "try", "type", "typeof", "undefined", "unknown", "var", "void", "while", "with", "yield"]
    static let python: Set<String> = ["False", "None", "True", "and", "as", "assert", "async", "await", "break", "case", "class", "continue", "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "match", "nonlocal", "not", "or", "pass", "raise", "return", "self", "try", "while", "with", "yield"]
    static let go: Set<String> = ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "false", "for", "func", "go", "goto", "if", "import", "interface", "iota", "map", "nil", "package", "range", "return", "select", "struct", "switch", "true", "type", "var"]
    static let rust: Set<String> = ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false", "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while"]
    static let cFamily: Set<String> = ["abstract", "auto", "bool", "boolean", "break", "byte", "case", "catch", "char", "class", "const", "constexpr", "continue", "default", "delete", "do", "double", "else", "enum", "explicit", "extends", "extern", "false", "final", "finally", "float", "for", "fun", "function", "goto", "if", "implements", "import", "include", "inline", "instanceof", "int", "interface", "internal", "long", "namespace", "new", "null", "nullptr", "object", "operator", "override", "package", "private", "protected", "public", "return", "short", "signed", "sizeof", "static", "struct", "super", "switch", "template", "this", "throw", "throws", "true", "try", "typedef", "typename", "union", "unsigned", "using", "val", "var", "virtual", "void", "volatile", "when", "while"]
    static let shell: Set<String> = ["case", "do", "done", "elif", "else", "esac", "exit", "export", "fi", "for", "function", "if", "in", "local", "readonly", "return", "set", "shift", "then", "unset", "until", "while"]
    static let ruby: Set<String> = ["alias", "and", "begin", "break", "case", "class", "def", "do", "else", "elsif", "end", "ensure", "false", "for", "if", "in", "module", "next", "nil", "not", "or", "redo", "require", "rescue", "retry", "return", "self", "super", "then", "true", "unless", "until", "when", "while", "yield"]
    static let sql: Set<String> = ["add", "all", "alter", "and", "as", "asc", "begin", "between", "by", "case", "check", "column", "commit", "constraint", "create", "cross", "default", "delete", "desc", "distinct", "drop", "else", "end", "exists", "foreign", "from", "full", "group", "having", "if", "in", "index", "inner", "insert", "into", "is", "join", "key", "left", "like", "limit", "not", "null", "offset", "on", "or", "order", "outer", "primary", "references", "right", "rollback", "select", "set", "table", "then", "union", "unique", "update", "values", "view", "when", "where", "with"]
}

// MARK: - View

/// Monospaced text with line numbers, syntax colours and git change marks in the gutter.
/// Lines are laid out lazily so large files stay cheap.
struct SourceTextView: View {
    let document: SourceDocument
    var marks: [Int: LineMark] = [:]

    var body: some View {
        let digits = max(2, String(document.lines.count).count)
        GeometryReader { geo in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(document.lines.indices, id: \.self) { i in
                        HStack(alignment: .center, spacing: 0) {
                            gutterMark(marks[i + 1])
                            Text(String(i + 1))
                                .foregroundStyle(.tertiary)
                                .frame(width: CGFloat(digits) * 7.5 + 6, alignment: .trailing)
                                .padding(.trailing, 12)
                            Text(document.attributed(i))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .frame(height: 17)
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .padding(.vertical, 8)
                .padding(.trailing, 12)
                // Short files start at the top left instead of floating in the middle of the pane.
                .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
            }
        }
    }

    @ViewBuilder private func gutterMark(_ mark: LineMark?) -> some View {
        switch mark {
        case .added:
            Rectangle().fill(Color(nsColor: .systemGreen)).frame(width: 3, height: 17).padding(.trailing, 3)
        case .modified:
            Rectangle().fill(Color(nsColor: .systemBlue)).frame(width: 3, height: 17).padding(.trailing, 3)
        case .removedBelow:
            Rectangle().fill(Color(nsColor: .systemRed)).frame(width: 6, height: 2)
                .frame(width: 6, height: 17, alignment: .bottomLeading)
        case nil:
            Color.clear.frame(width: 6, height: 17)
        }
    }
}
