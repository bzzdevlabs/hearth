import SwiftUI
import AppKit

// MARK: - Model

struct MarkdownList: Equatable {
    var ordered: Bool
    var start: Int
    var items: [MarkdownListItem]
}

struct MarkdownListItem: Equatable {
    var text: String
    /// nil = plain item, true/false = GFM task item.
    var checked: Bool?
    /// Nested lists and fenced code blocks that belong to this item.
    var extra: [MarkdownBlock]
}

struct MarkdownTable: Equatable {
    enum Align: Equatable { case none, left, center, right }
    var header: [String]
    var aligns: [Align]
    var rows: [[String]]
}

struct MarkdownBlock: Identifiable, Equatable {
    enum Kind: Equatable {
        case paragraph(String)
        case heading(level: Int, text: String)
        case code(language: String, code: String)
        case list(MarkdownList)
        case quote([MarkdownBlock])
        case table(MarkdownTable)
        case rule
    }

    /// Stable id: position among siblings + kind tag.
    let id: String
    let kind: Kind

    init(index: Int, kind: Kind) {
        self.kind = kind
        let tag: String
        switch kind {
        case .paragraph: tag = "p"
        case .heading: tag = "h"
        case .code: tag = "c"
        case .list: tag = "l"
        case .quote: tag = "q"
        case .table: tag = "t"
        case .rule: tag = "r"
        }
        self.id = "\(index)\(tag)"
    }
}

// MARK: - Parser

enum MarkdownParser {
    /// Pure, single pass (per nesting level) over the UTF-8 bytes. No regex.
    /// With `streaming` true, constructs that are obviously still being typed
    /// (lone list/heading markers, partial fences, partial table delimiter rows)
    /// are kept in a stable shape or held back instead of flickering.
    static func parse(_ text: String, streaming: Bool = false) -> [MarkdownBlock] {
        if text.isEmpty { return [] }
        var bytes = [UInt8]()
        bytes.reserveCapacity(text.utf8.count)
        var prevCR = false
        for c in text.utf8 {
            if c == 13 {
                bytes.append(10)
                prevCR = true
            } else {
                if c == 10 && prevCR { prevCR = false; continue }   // CRLF -> single LF
                prevCR = false
                bytes.append(c)
            }
        }
        return BlockParser(bytes: bytes, streaming: streaming).run()
    }

    // Small cache for finished (non-streaming) texts so historical messages are not re-parsed.
    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: [MarkdownBlock]] = [:]

    static func cachedParse(_ text: String, streaming: Bool) -> [MarkdownBlock] {
        if streaming { return parse(text, streaming: true) }
        cacheLock.lock()
        if let hit = cache[text] { cacheLock.unlock(); return hit }
        cacheLock.unlock()
        let blocks = parse(text)
        cacheLock.lock()
        if cache.count >= 64 { cache.removeAll(keepingCapacity: true) }
        cache[text] = blocks
        cacheLock.unlock()
        return blocks
    }
}

private final class RawItem {
    let indent: Int
    let ordered: Bool
    let num: Int
    let checked: Bool?
    var buf: [UInt8]
    init(indent: Int, ordered: Bool, num: Int, checked: Bool?, buf: [UInt8]) {
        self.indent = indent; self.ordered = ordered; self.num = num
        self.checked = checked; self.buf = buf
    }
}

private enum RawEntry {
    case item(RawItem)
    case code(indent: Int, lang: String, code: String)
}

private struct FenceOpen {
    var char: UInt8
    var len: Int
    var indent: Int
    var lang: String
}

private struct ListMarker {
    var indent: Int
    var ordered: Bool
    var num: Int
    var contentStart: Int
}

private final class BlockParser {
    let b: [UInt8]
    let ls: [Int]
    let le: [Int]
    let n: Int
    let streaming: Bool
    var out: [MarkdownBlock] = []

    init(bytes: [UInt8], streaming: Bool) {
        var starts = [Int](), ends = [Int]()
        var st = 0
        for i in 0..<bytes.count where bytes[i] == 10 {
            starts.append(st); ends.append(i); st = i + 1
        }
        if st < bytes.count { starts.append(st); ends.append(bytes.count) }
        self.b = bytes
        self.ls = starts
        self.le = ends
        self.n = starts.count
        self.streaming = streaming
    }

    // MARK: Line helpers

    @inline(__always) func lead(_ i: Int) -> (indent: Int, pos: Int) {
        var p = ls[i]
        let e = le[i]
        var ind = 0
        while p < e {
            let c = b[p]
            if c == 32 { ind += 1 } else if c == 9 { ind += 4 - ind % 4 } else { break }
            p += 1
        }
        return (ind, p)
    }

    @inline(__always) func trimEnd(_ p: Int, _ e: Int) -> Int {
        var e = e
        while e > p && (b[e - 1] == 32 || b[e - 1] == 9) { e -= 1 }
        return e
    }

    func str(_ a: Int, _ z: Int) -> String {
        String(decoding: b[a..<z], as: UTF8.self)
    }

    func isBlank(_ i: Int) -> Bool { lead(i).pos >= le[i] }

    func hasPipe(_ i: Int) -> Bool {
        var p = ls[i]
        let e = le[i]
        while p < e { if b[p] == 124 { return true }; p += 1 }
        return false
    }

    // MARK: Line classifiers

    func isHR(_ i: Int) -> Bool {
        let (ind, pos) = lead(i)
        guard ind < 4, pos < le[i] else { return false }
        let c = b[pos]
        guard c == 45 || c == 42 || c == 95 else { return false }
        var count = 0
        var p = pos
        while p < le[i] {
            let d = b[p]
            if d == c { count += 1 } else if d != 32 && d != 9 { return false }
            p += 1
        }
        return count >= 3
    }

    func heading(_ i: Int) -> (level: Int, text: String)? {
        let (ind, pos) = lead(i)
        let e = le[i]
        guard ind < 4, pos < e, b[pos] == 35 else { return nil }
        var p = pos
        while p < e && b[p] == 35 { p += 1 }
        let level = p - pos
        guard level <= 6 else { return nil }
        if p < e && b[p] != 32 && b[p] != 9 { return nil }
        while p < e && (b[p] == 32 || b[p] == 9) { p += 1 }
        var z = trimEnd(p, e)
        var q = z
        while q > p && b[q - 1] == 35 { q -= 1 }
        if q == p { z = p } else if b[q - 1] == 32 || b[q - 1] == 9 { z = trimEnd(p, q) }
        return (level, str(p, z))
    }

    func fenceOpen(_ i: Int, anyIndent: Bool = false) -> FenceOpen? {
        let (ind, pos) = lead(i)
        let e = le[i]
        guard pos < e, anyIndent || ind < 4 else { return nil }
        let c = b[pos]
        guard c == 96 || c == 126 else { return nil }
        var p = pos
        while p < e && b[p] == c { p += 1 }
        let len = p - pos
        guard len >= 3 else { return nil }
        while p < e && (b[p] == 32 || b[p] == 9) { p += 1 }
        let z = trimEnd(p, e)
        var w = p
        while w < z && b[w] != 32 && b[w] != 9 {
            if c == 96 && b[w] == 96 { return nil }
            w += 1
        }
        if c == 96 { var k = w; while k < z { if b[k] == 96 { return nil }; k += 1 } }
        return FenceOpen(char: c, len: len, indent: ind, lang: str(p, w))
    }

    /// Lines like "-", "##", "1.", "``", ">" that are just the start of a construct.
    func isPartialMarker(_ i: Int) -> Bool {
        let (_, pos) = lead(i)
        let e = trimEnd(pos, le[i])
        let len = e - pos
        guard len > 0, len <= 9 else { return false }
        let c = b[pos]
        switch c {
        case 45, 42, 95, 43: return len <= 2 && b[pos..<e].allSatisfy { $0 == c }
        case 35: return len <= 6 && b[pos..<e].allSatisfy { $0 == 35 }
        case 96, 126: return len <= 2 && b[pos..<e].allSatisfy { $0 == c }
        case 62: return len == 1
        case 48...57:
            var p = pos
            while p < e && b[p] >= 48 && b[p] <= 57 { p += 1 }
            return p == e - 1 && (b[p] == 46 || b[p] == 41)
        default: return false
        }
    }

    func listMarker(_ j: Int) -> ListMarker? {
        let (ind, pos) = lead(j)
        let e = le[j]
        guard pos < e else { return nil }
        var p = pos
        var ordered = false
        var num = 0
        let c = b[p]
        if c == 45 || c == 42 || c == 43 {
            p += 1
        } else if c >= 48 && c <= 57 {
            var d = 0
            while p < e && b[p] >= 48 && b[p] <= 57 && d < 9 { num = num * 10 + Int(b[p] - 48); p += 1; d += 1 }
            guard p < e, b[p] == 46 || b[p] == 41 else { return nil }
            p += 1
            ordered = true
        } else {
            return nil
        }
        guard p < e, b[p] == 32 || b[p] == 9 else { return nil }
        while p < e && (b[p] == 32 || b[p] == 9) { p += 1 }
        return ListMarker(indent: ind, ordered: ordered, num: num, contentStart: p)
    }

    // MARK: Tables

    func splitCells(_ i: Int) -> [String] {
        let (_, pos) = lead(i)
        var e = trimEnd(pos, le[i])
        var p = pos
        if p < e && b[p] == 124 { p += 1 }
        if e > p && b[e - 1] == 124 && !(e - 2 >= p && b[e - 2] == 92) { e -= 1 }
        var cells = [String]()
        var cur = [UInt8]()
        func flush() {
            var s = 0, t = cur.count
            while s < t && (cur[s] == 32 || cur[s] == 9) { s += 1 }
            while t > s && (cur[t - 1] == 32 || cur[t - 1] == 9) { t -= 1 }
            cells.append(String(decoding: cur[s..<t], as: UTF8.self))
            cur.removeAll(keepingCapacity: true)
        }
        while p < e {
            let c = b[p]
            if c == 92 && p + 1 < e && b[p + 1] == 124 { cur.append(124); p += 2; continue }
            if c == 124 { flush() } else { cur.append(c) }
            p += 1
        }
        flush()
        return cells
    }

    func delimiterAligns(_ i: Int) -> [MarkdownTable.Align]? {
        let (_, pos) = lead(i)
        let e = le[i]
        guard pos < e else { return nil }
        let f = b[pos]
        guard f == 124 || f == 58 || f == 45 else { return nil }
        var aligns = [MarkdownTable.Align]()
        for cell in splitCells(i) {
            let u = Array(cell.utf8)
            guard !u.isEmpty else { return nil }
            var s = 0, t = u.count
            let left = u[s] == 58
            if left { s += 1 }
            let right = t > s && u[t - 1] == 58
            if right { t -= 1 }
            guard t > s else { return nil }
            for k in s..<t where u[k] != 45 { return nil }
            aligns.append(left && right ? .center : left ? .left : right ? .right : .none)
        }
        return aligns.isEmpty ? nil : aligns
    }

    /// While streaming, the last line may be a not-yet-complete delimiter row ("|---", "| :--").
    func isPartialDelimiter(_ i: Int) -> Bool {
        let (_, pos) = lead(i)
        let e = trimEnd(pos, le[i])
        guard e > pos else { return false }
        var p = pos
        while p < e { let c = b[p]; if c != 124 && c != 45 && c != 58 && c != 32 && c != 9 { return false }; p += 1 }
        return true
    }

    func tableStartKind(_ j: Int) -> Int {   // 0 none, 1 full, 2 streaming partial delimiter, 3 streaming header only
        guard hasPipe(j) || (streaming && j == n - 1) else { return 0 }
        if j + 1 < n {
            if let a = delimiterAligns(j + 1), a.count == splitCells(j).count { return 1 }
            if streaming && j + 1 == n - 1 && isPartialDelimiter(j + 1) && hasPipe(j) { return 2 }
        } else if streaming {
            let (_, pos) = lead(j)
            if pos < le[j] && b[pos] == 124 { return 3 }
        }
        return 0
    }

    func parseTable(_ i: Int, kind: Int) -> (MarkdownTable, Int) {
        let header = splitCells(i)
        var aligns = [MarkdownTable.Align](repeating: .none, count: header.count)
        var j = i + 1
        if kind == 1 {
            let a = delimiterAligns(i + 1) ?? []
            for (k, v) in a.enumerated() where k < aligns.count { aligns[k] = v }
            j = i + 2
        } else if kind == 2 {
            j = i + 2
        }
        var rows = [[String]]()
        if kind == 1 {
            while j < n, !isBlank(j), hasPipe(j), fenceOpen(j) == nil {
                var cells = splitCells(j)
                if cells.count < header.count { cells += [String](repeating: "", count: header.count - cells.count) }
                else if cells.count > header.count { cells.removeLast(cells.count - header.count) }
                rows.append(cells)
                j += 1
            }
        }
        return (MarkdownTable(header: header, aligns: aligns, rows: rows), kind == 3 ? i + 1 : j)
    }

    // MARK: Blocks

    func add(_ kind: MarkdownBlock.Kind) {
        out.append(MarkdownBlock(index: out.count, kind: kind))
    }

    func startsBlock(_ j: Int) -> Bool {
        let (ind, pos) = lead(j)
        if ind < 4 {
            if fenceOpen(j) != nil || heading(j) != nil || isHR(j) { return true }
            if b[pos] == 62 { return true }
            if tableStartKind(j) == 1 { return true }
        }
        return listMarker(j) != nil
    }

    func run() -> [MarkdownBlock] {
        var i = 0
        while i < n {
            if isBlank(i) { i += 1; continue }
            let (ind, pos) = lead(i)
            if streaming && i == n - 1 && isPartialMarker(i) { break }
            if ind < 4 {
                if let f = fenceOpen(i) {
                    let (code, next) = parseFence(i, f)
                    add(.code(language: f.lang, code: code)); i = next; continue
                }
                if let h = heading(i) { add(.heading(level: h.level, text: h.text)); i += 1; continue }
                if isHR(i) { add(.rule); i += 1; continue }
                if b[pos] == 62 { i = parseQuote(i); continue }
                let tk = tableStartKind(i)
                if tk != 0 {
                    let (t, next) = parseTable(i, kind: tk)
                    add(.table(t)); i = next; continue
                }
            }
            if listMarker(i) != nil { i = parseList(i); continue }
            i = parseParagraph(i)
        }
        return out
    }

    func parseParagraph(_ i: Int) -> Int {
        var j = i
        var buf = [UInt8]()
        while j < n {
            if j > i {
                if isBlank(j) || startsBlock(j) { break }
                if streaming && j == n - 1 && isPartialMarker(j) { break }
            }
            let (_, pos) = lead(j)
            let e = trimEnd(pos, le[j])
            if j > i { buf.append(10) }
            buf.append(contentsOf: b[pos..<e])
            j += 1
        }
        add(.paragraph(String(decoding: buf, as: UTF8.self)))
        return j
    }

    func parseFence(_ i: Int, _ f: FenceOpen) -> (String, Int) {
        var j = i + 1
        var content = [UInt8]()
        var first = true
        while j < n {
            let (ind, pos) = lead(j)
            let e = le[j]
            if ind < 4, pos < e, b[pos] == f.char {
                var q = pos
                while q < e && b[q] == f.char { q += 1 }
                if q - pos >= f.len && trimEnd(q, e) == q { j += 1; break }
                if streaming && j == n - 1 && trimEnd(q, e) == q { j += 1; break }   // half-typed closing fence
            }
            if !first { content.append(10) }
            first = false
            var p = ls[j]
            var strip = f.indent
            while strip > 0 && p < e && b[p] == 32 { p += 1; strip -= 1 }
            content.append(contentsOf: b[p..<e])
            j += 1
        }
        return (String(decoding: content, as: UTF8.self), j)
    }

    func parseQuote(_ i: Int) -> Int {
        var j = i
        var inner = [UInt8]()
        while j < n {
            let (ind, pos) = lead(j)
            guard ind < 4, pos < le[j], b[pos] == 62 else { break }
            var p = pos + 1
            if p < le[j] && b[p] == 32 { p += 1 }
            inner.append(contentsOf: b[p..<le[j]])
            inner.append(10)
            j += 1
        }
        let sub = BlockParser(bytes: inner, streaming: streaming).run()
        add(.quote(sub))
        return j
    }

    func parseList(_ i: Int) -> Int {
        var entries = [RawEntry]()
        var last: RawItem?
        var j = i
        let first = listMarker(i)
        // A different list kind at the base indent starts a new list.
        func switchesKind(_ m: ListMarker) -> Bool {
            guard let f = first else { return false }
            return m.indent <= f.indent && m.ordered != f.ordered
        }
        while j < n {
            if isBlank(j) {
                var k = j + 1
                while k < n && isBlank(k) { k += 1 }
                if k >= n { j = k; break }
                if isHR(k) { break }
                if let m = listMarker(k), switchesKind(m) { break }
                if listMarker(k) != nil || (lead(k).indent >= 2 && last != nil && fenceOpen(k, anyIndent: true) != nil) {
                    j = k; continue
                }
                if lead(k).indent >= 2 && heading(k) == nil { j = k; continue }
                break
            }
            if isHR(j) { break }
            if streaming && j == n - 1 && isPartialMarker(j) { break }
            if let m = listMarker(j) {
                if switchesKind(m) { break }
                var s = m.contentStart
                let e = trimEnd(s, le[j])
                var checked: Bool? = nil
                if e - s >= 3, b[s] == 91, b[s + 2] == 93, b[s + 1] == 32 || b[s + 1] == 120 || b[s + 1] == 88,
                   e - s == 3 || b[s + 3] == 32 || b[s + 3] == 9 {
                    checked = b[s + 1] != 32
                    s += 3
                    while s < e && (b[s] == 32 || b[s] == 9) { s += 1 }
                } else if streaming && j == n - 1 && e - s <= 2 && e > s && b[s] == 91 {
                    s = e   // "[", "[ " or "[x" still being typed
                }
                let item = RawItem(indent: m.indent, ordered: m.ordered, num: m.num, checked: checked,
                                   buf: Array(b[s..<max(s, e)]))
                entries.append(.item(item))
                last = item
                j += 1
                continue
            }
            if last != nil, let f = fenceOpen(j, anyIndent: true), f.indent >= 2 {
                let (code, next) = parseFence(j, f)
                entries.append(.code(indent: f.indent, lang: f.lang, code: code))
                j = next
                continue
            }
            let (ind, pos) = lead(j)
            if ind >= 1, let item = last, heading(j) == nil, b[pos] != 62 {
                let e = trimEnd(pos, le[j])
                item.buf.append(10)
                item.buf.append(contentsOf: b[pos..<e])
                j += 1
                continue
            }
            break
        }
        var idx = 0
        while idx < entries.count {
            guard case .item = entries[idx] else { idx += 1; continue }
            let list = buildLevel(entries, &idx, top: true)
            add(.list(list))
            // a top-level list consumes everything; loop only guards pathological input
        }
        return max(j, i + 1)
    }

    func buildLevel(_ es: [RawEntry], _ idx: inout Int, top: Bool) -> MarkdownList {
        guard case .item(let f) = es[idx] else { return MarkdownList(ordered: false, start: 1, items: []) }
        let lvl = f.indent
        var items = [MarkdownListItem]()
        func make(_ it: RawItem) -> MarkdownListItem {
            MarkdownListItem(text: String(decoding: it.buf, as: UTF8.self), checked: it.checked, extra: [])
        }
        while idx < es.count {
            switch es[idx] {
            case .item(let it):
                if it.indent < lvl && !top { return finish(f, items) }
                if it.indent > lvl && !items.isEmpty {
                    let sub = buildLevel(es, &idx, top: false)
                    items[items.count - 1].extra.append(
                        MarkdownBlock(index: items[items.count - 1].extra.count, kind: .list(sub)))
                    continue
                }
                items.append(make(it))
                idx += 1
            case .code(let ind, let lang, let code):
                if ind <= lvl && !top { return finish(f, items) }
                if !items.isEmpty {
                    items[items.count - 1].extra.append(
                        MarkdownBlock(index: items[items.count - 1].extra.count, kind: .code(language: lang, code: code)))
                }
                idx += 1
            }
        }
        return finish(f, items)
    }

    func finish(_ f: RawItem, _ items: [MarkdownListItem]) -> MarkdownList {
        MarkdownList(ordered: f.ordered, start: f.num, items: items)
    }
}

// MARK: - Inline rendering cache

private final class InlineBox {
    let value: AttributedString
    init(_ v: AttributedString) { value = v }
}

private enum Inline {
    static let cache: NSCache<NSString, InlineBox> = {
        let c = NSCache<NSString, InlineBox>()
        c.countLimit = 3000
        return c
    }()

    static func attributed(_ s: String) -> AttributedString {
        let key = s as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        var result: AttributedString
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        if var parsed = try? AttributedString(markdown: s, options: options) {
            var codeRanges = [Range<AttributedString.Index>]()
            for run in parsed.runs {
                if let intent = run.inlinePresentationIntent, intent.contains(.code) { codeRanges.append(run.range) }
            }
            for r in codeRanges { parsed[r].backgroundColor = Color.primary.opacity(0.08) }
            result = parsed
        } else {
            result = AttributedString(s)
        }
        cache.setObject(InlineBox(result), forKey: key)
        return result
    }
}

// MARK: - Views

struct MarkdownView: View {
    let text: String
    let streaming: Bool

    init(_ text: String, streaming: Bool = false) {
        self.text = text
        self.streaming = streaming
    }

    var body: some View {
        let blocks = MarkdownParser.cachedParse(text, streaming: streaming)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(blocks) { block in
                MarkdownBlockView(block: block, depth: 0).equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .environment(\.openURL, OpenURLAction { url in
            switch url.scheme?.lowercased() {
            case "http", "https", "mailto":
                NSWorkspace.shared.open(url)
            default:
                break
            }
            return .handled
        })
    }
}

private struct MarkdownBlockView: View, Equatable {
    let block: MarkdownBlock
    let depth: Int

    var body: some View {
        switch block.kind {
        case .paragraph(let t):
            Text(Inline.attributed(t))
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .heading(let level, let t):
            Text(Inline.attributed(t))
                .font(Self.headingFont(level))
                .foregroundStyle(level == 6 ? .secondary : .primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, level <= 2 ? 6 : 2)
        case .code(let lang, let code):
            CodeBlockView(language: lang, code: code).equatable()
        case .list(let list):
            MarkdownListView(list: list, depth: depth)
        case .quote(let blocks):
            VStack(alignment: .leading, spacing: 8) {
                ForEach(blocks) { MarkdownBlockView(block: $0, depth: depth).equatable() }
            }
            .foregroundStyle(.secondary)
            .padding(.leading, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(alignment: .leading) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(Color.secondary.opacity(0.45))
                    .frame(width: 3)
            }
        case .table(let table):
            MarkdownTableView(table: table)
        case .rule:
            Divider().padding(.vertical, 4)
        }
    }

    static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return .system(size: 24, weight: .bold)
        case 2: return .system(size: 20, weight: .semibold)
        case 3: return .system(size: 17, weight: .semibold)
        case 4: return .system(size: 15, weight: .semibold)
        default: return .system(size: 13, weight: .semibold)
        }
    }
}

private struct MarkdownListView: View, Equatable {
    let list: MarkdownList
    let depth: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(list.items.enumerated()), id: \.offset) { idx, item in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    marker(idx: idx, item: item)
                    VStack(alignment: .leading, spacing: 4) {
                        if !item.text.isEmpty || item.extra.isEmpty {
                            Text(Inline.attributed(item.text))
                                .lineSpacing(3)
                                .foregroundStyle(item.checked == true ? .secondary : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        ForEach(item.extra) { MarkdownBlockView(block: $0, depth: depth + 1).equatable() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, depth == 0 ? 2 : 0)
    }

    @ViewBuilder
    private func marker(idx: Int, item: MarkdownListItem) -> some View {
        if let checked = item.checked {
            Image(systemName: checked ? "checkmark.square.fill" : "square")
                .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                .frame(minWidth: 16)
        } else if list.ordered {
            Text("\(list.start + idx).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 22, alignment: .trailing)
        } else {
            Text(depth == 0 ? "\u{2022}" : depth == 1 ? "\u{25E6}" : "\u{25AA}")
                .foregroundStyle(.secondary)
                .frame(minWidth: 16)
        }
    }
}

private struct CodeBlockView: View, Equatable {
    let language: String
    let code: String

    @State private var copied = false

    static func == (a: CodeBlockView, b: CodeBlockView) -> Bool {
        a.language == b.language && a.code == b.code
    }

    var body: some View {
        let lineCount = code.utf8.reduce(1) { $0 + ($1 == 10 ? 1 : 0) }
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "code" : language)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button(action: copy) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .frame(width: 18, height: 16)
                }
                .buttonStyle(.plain)
                .help("Copy code")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.primary.opacity(0.05))

            Divider().opacity(0.5)

            let text = Text(verbatim: code)
                .font(.system(size: 12.5, design: .monospaced))
                .lineSpacing(2)
                .fixedSize(horizontal: true, vertical: true)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            if lineCount > 60 {
                ScrollView([.horizontal, .vertical]) { text }
                    .frame(maxHeight: 480)
            } else {
                ScrollView(.horizontal, showsIndicators: true) { text }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12), lineWidth: 1))
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }
}

private struct MarkdownTableView: View, Equatable {
    let table: MarkdownTable

    private func frameAlignment(_ a: MarkdownTable.Align) -> Alignment {
        switch a {
        case .center: return .center
        case .right: return .trailing
        default: return .leading
        }
    }

    private func textAlignment(_ a: MarkdownTable.Align) -> TextAlignment {
        switch a {
        case .center: return .center
        case .right: return .trailing
        default: return .leading
        }
    }

    private func cell(_ s: String, col: Int, header: Bool) -> some View {
        let a = col < table.aligns.count ? table.aligns[col] : .none
        return Text(Inline.attributed(s))
            .fontWeight(header ? .semibold : .regular)
            .multilineTextAlignment(textAlignment(a))
            .frame(maxWidth: .infinity, alignment: frameAlignment(a))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
    }

    private var grid: some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(table.header.enumerated()), id: \.offset) { c, h in
                    cell(h, col: c, header: true)
                }
            }
            .background(Color.primary.opacity(0.06))
            ForEach(Array(table.rows.enumerated()), id: \.offset) { _, row in
                Divider().gridCellUnsizedAxes(.horizontal).gridCellColumns(max(1, table.header.count))
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { c, v in
                        cell(v, col: c, header: false)
                    }
                }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.15), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            grid
            ScrollView(.horizontal) { grid.fixedSize() }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
