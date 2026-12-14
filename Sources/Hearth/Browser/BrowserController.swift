import AppKit
import Foundation
import Observation
import WebKit

/// One integrated browser (one per session, created lazily). The user sees and can use the same
/// web view the agent drives.
@MainActor
@Observable
final class BrowserController: NSObject {
    let webView: WKWebView
    var urlString: String = ""
    var title: String = ""
    var isLoading = false
    var canGoBack = false
    var canGoForward = false
    var estimatedProgress: Double = 0
    /// True once anything has been loaded (drives the pane's empty state).
    var hasContent = false

    /// Default viewport used when the web view is not on screen.
    static let defaultSize = CGSize(width: 1280, height: 800)
    static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15"

    // MARK: Internal state (not observed)

    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    /// Incremented whenever a main-frame navigation starts.
    @ObservationIgnored private var navStarts = 0
    /// Incremented whenever a main-frame navigation finishes or fails.
    @ObservationIgnored private var navEnds = 0
    @ObservationIgnored private var navCommits = 0
    @ObservationIgnored private var lastNavError: Error?
    /// Notes (dialogs, refused downloads, blocked schemes) surfaced in the next snapshot.
    @ObservationIgnored private var pendingNotes: [String] = []
    /// Offscreen window that hosts the web view while the pane is not showing, so it keeps rendering.
    @ObservationIgnored private var parkingWindow: NSWindow?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.preferences.isElementFullscreenEnabled = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        webView = WKWebView(frame: CGRect(origin: .zero, size: Self.defaultSize), configuration: config)
        super.init()
        webView.customUserAgent = Self.userAgent
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observe()
        park()
    }

    private func observe() {
        func on<V>(_ kp: KeyPath<WKWebView, V>, _ apply: @escaping @MainActor (BrowserController, WKWebView) -> Void) {
            observations.append(webView.observe(kp, options: [.initial, .new]) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    apply(self, wv)
                }
            })
        }
        on(\.url) { s, wv in
            s.urlString = wv.url?.absoluteString ?? ""
            if let u = wv.url, u.absoluteString != "about:blank" { s.hasContent = true }
        }
        on(\.title) { s, wv in s.title = wv.title ?? "" }
        on(\.isLoading) { s, wv in s.isLoading = wv.isLoading }
        on(\.canGoBack) { s, wv in s.canGoBack = wv.canGoBack }
        on(\.canGoForward) { s, wv in s.canGoForward = wv.canGoForward }
        on(\.estimatedProgress) { s, wv in s.estimatedProgress = wv.estimatedProgress }
    }

    // MARK: Hosting

    /// Put the web view in an invisible offscreen window so it keeps a sensible size, keeps
    /// running timers and can be snapshotted while no pane shows it.
    func park() {
        let win: NSWindow
        if let w = parkingWindow {
            win = w
        } else {
            win = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: Self.defaultSize.width, height: Self.defaultSize.height),
                           styleMask: [.borderless], backing: .buffered, defer: false)
            win.isReleasedWhenClosed = false
            win.ignoresMouseEvents = true
            win.alphaValue = 0
            win.hasShadow = false
            win.collectionBehavior = [.transient, .ignoresCycle, .stationary]
            win.isExcludedFromWindowsMenu = true
            win.contentView = NSView(frame: CGRect(origin: .zero, size: Self.defaultSize))
            parkingWindow = win
        }
        guard let content = win.contentView else { return }
        if webView.superview !== content {
            webView.removeFromSuperview()
            webView.frame = content.bounds
            webView.autoresizingMask = [.width, .height]
            content.addSubview(webView)
        }
        win.orderBack(nil)
    }

    /// Move the web view into a visible container (used by `BrowserPane`).
    func attach(to container: NSView) {
        guard webView.superview !== container else { return }
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
        parkingWindow?.orderOut(nil)
    }

    /// Called when a pane container goes away; re-park only if the web view still lives there.
    func detach(from container: NSView) {
        guard webView.superview === container else { return }
        park()
    }

    // MARK: User-facing controls

    func goBack() { webView.goBack() }
    func goForward() { webView.goForward() }
    func reload() { webView.reload() }
    func stop() { webView.stopLoading() }

    /// URL bar entry: URLs load directly, anything else becomes a web search.
    func load(userInput: String) {
        let text = userInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let url: URL?
        if let u = try? Self.normalizedURL(text), !text.contains(" ") {
            url = u
        } else {
            var c = URLComponents(string: "https://duckduckgo.com/")!
            c.queryItems = [URLQueryItem(name: "q", value: text)]
            url = c.url
        }
        if let url { webView.load(URLRequest(url: url)) }
    }

    /// Turn model or user input into an allowed URL (http, https, about). Throws for other schemes.
    static func normalizedURL(_ raw: String) throws -> URL {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("<"), s.hasSuffix(">") { s = String(s.dropFirst().dropLast()) }
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count > 1 { s = String(s.dropFirst().dropLast()) }
        guard !s.isEmpty else { throw ToolError("Empty URL.") }
        let lower = s.lowercased()
        if lower.hasPrefix("//") { s = "https:" + s }
        else if !lower.contains("://") && !lower.hasPrefix("about:") {
            if let colon = lower.firstIndex(of: ":"),
               ["javascript", "data", "file", "blob", "mailto", "tel", "vbscript"].contains(String(lower[..<colon])) {
                throw ToolError("Scheme \"\(lower[..<colon]):\" is not allowed. Use an http(s) URL.")
            }
            let local = lower.hasPrefix("localhost") || lower.hasPrefix("127.0.0.1") || lower.hasPrefix("[::1]")
            s = (local ? "http://" : "https://") + s
        }
        guard let url = URL(string: s) ?? URL(string: s.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? s),
              let scheme = url.scheme?.lowercased() else {
            throw ToolError("Invalid URL: \(raw)")
        }
        guard ["http", "https", "about"].contains(scheme) else {
            throw ToolError("Scheme \"\(scheme):\" is not allowed. Use an http(s) URL.")
        }
        if scheme != "about", (url.host ?? "").isEmpty { throw ToolError("Invalid URL (no host): \(raw)") }
        return url
    }

    // MARK: Agent driving API

    /// Load a URL and wait for it to finish (or ~25 s), then let client-rendered content settle.
    func navigate(_ raw: String) async throws {
        let url = try Self.normalizedURL(raw)
        let startCommits = navCommits
        let startEnds = navEnds
        lastNavError = nil
        let notesBefore = pendingNotes.count
        webView.load(URLRequest(url: url))
        await waitUntil(timeout: 25) { [unowned self] in self.navEnds > startEnds && !self.webView.isLoading }
        if navCommits == startCommits,
           let note = pendingNotes.dropFirst(notesBefore).first(where: { $0.hasPrefix("Download refused") || $0.hasPrefix("Blocked") }) {
            pendingNotes.removeAll { $0 == note }
            throw ToolError(note)
        }
        if let err = lastNavError, navCommits == startCommits {
            throw ToolError("Could not load \(url.absoluteString): \(err.localizedDescription)")
        }
        if navCommits == startCommits && navEnds == startEnds {
            if webView.url == nil || webView.url?.absoluteString == "about:blank" {
                throw ToolError("Timed out loading \(url.absoluteString).")
            }
        }
        await settle()
    }

    /// Wait after an action (click, Enter) in case it started a navigation; then settle.
    private func waitAfterAction(startStarts: Int, startURL: URL?) async {
        await waitUntil(timeout: 1.2) { [unowned self] in
            self.navStarts > startStarts || self.webView.isLoading || self.webView.url != startURL
        }
        if navStarts > startStarts || webView.isLoading {
            await waitUntil(timeout: 25) { [unowned self] in !self.webView.isLoading }
        }
        await settle()
    }

    /// Short pause so pages rendered by JavaScript have content: wait until the visible text
    /// length stops changing (max ~2 s).
    private func settle() async {
        var last = -1
        var stable = 0
        let deadline = Date().addingTimeInterval(2.0)
        try? await Task.sleep(nanoseconds: 250_000_000)
        while Date() < deadline {
            let n = (try? await js("""
                return JSON.stringify([document.readyState, (document.body && document.body.innerText || '').length]);
                """)) ?? "[]"
            let parts = JSONValue.parse(n)?.arrayValue ?? []
            let ready = parts.first?.stringValue ?? ""
            let len = parts.count > 1 ? (parts[1].intValue ?? 0) : 0
            if len == last && ready != "loading" && len > 0 {
                stable += 1
                if stable >= 2 { return }
            } else {
                stable = 0
            }
            last = len
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    private func waitUntil(timeout: TimeInterval, _ cond: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !cond() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// Run a JS function body (must `return` a string) in Hearth's isolated content world.
    @discardableResult
    private func js(_ body: String, _ args: [String: Any] = [:]) async throws -> String {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            webView.callAsyncJavaScript(body, arguments: args, in: nil, in: .defaultClient) { result in
                switch result {
                case .success(let v): cont.resume(returning: (v as? String) ?? "")
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
    }

    /// What the model "sees": URL, title, notes, then visible text with `[ref]`-tagged interactive elements.
    func snapshot(maxChars: Int = 10_000) async throws -> String {
        var header = "URL: \(webView.url?.absoluteString ?? "(none)")\nTitle: \(webView.title ?? "")\n"
        if webView.isLoading { header += "(page still loading)\n" }
        if !pendingNotes.isEmpty {
            header += pendingNotes.map { "Note: \($0)" }.joined(separator: "\n") + "\n"
            pendingNotes.removeAll()
        }
        guard let url = webView.url, url.absoluteString != "about:blank" else {
            return header + "\n(No page loaded. Use browser_navigate to open a URL.)"
        }
        let raw: String
        do {
            raw = try await js(Self.snapshotJS, ["maxChars": maxChars])
        } catch {
            return header + "\n(Could not read the page: \(error.localizedDescription))"
        }
        guard let obj = JSONValue.parse(raw) else { return header + "\n(Could not read the page.)" }
        var body = (obj.string("text") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if let s = obj.string("scroll") { header += "Scroll: \(s)\n" }
        if body.isEmpty { body = "(page has no visible text)" }
        if obj.bool("truncated") == true { body += "\n… [page continues; content beyond this point omitted]" }
        let out = header + "---\n" + body
        return out.clipped(maxChars, note: "snapshot truncated")
    }

    private func checkRef(_ raw: String, ref: Int) throws -> JSONValue {
        guard let r = JSONValue.parse(raw) else { throw ToolError("Browser action failed.") }
        if let err = r.string("error") {
            if err == "notfound" { throw ToolError("ref \(ref) not found — take a new snapshot (browser_snapshot) and use a ref from it.") }
            throw ToolError(err)
        }
        return r
    }

    /// Click the element tagged `[ref]` in the last snapshot; waits for any navigation it starts.
    func click(ref: Int) async throws {
        let starts = navStarts
        let url = webView.url
        let raw = try await js(Self.lookupJS + Self.clickJS, ["ref": ref])
        _ = try checkRef(raw, ref: ref)
        await waitAfterAction(startStarts: starts, startURL: url)
    }

    /// Type into a text field / textarea / contenteditable (or choose an option of a select).
    /// `submit` presses Enter and submits the enclosing form.
    func type(ref: Int, text: String, submit: Bool) async throws {
        let starts = navStarts
        let url = webView.url
        let raw = try await js(Self.lookupJS + Self.typeJS, ["ref": ref, "text": text, "submit": submit])
        _ = try checkRef(raw, ref: ref)
        await waitAfterAction(startStarts: starts, startURL: url)
    }

    /// Scroll the page by a number of viewport heights (negative = up). Returns nothing; take a snapshot after.
    func scroll(by pages: Double) async throws {
        _ = try await js("window.scrollBy(0, window.innerHeight * pages * 0.9); return '';", ["pages": pages])
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    /// Base64 JPEG of the visible viewport, downscaled to at most `maxWidth` points wide.
    func screenshot(maxWidth: CGFloat = 1280) async throws -> String {
        if webView.window == nil { park() }
        if webView.bounds.width < 10 || webView.bounds.height < 10 {
            webView.frame = CGRect(origin: .zero, size: Self.defaultSize)
        }
        let config = WKSnapshotConfiguration()
        let w = webView.bounds.width
        config.snapshotWidth = NSNumber(value: Double(min(maxWidth, w)))
        config.afterScreenUpdates = true
        let image: NSImage = try await withCheckedThrowingContinuation { cont in
            webView.takeSnapshot(with: config) { img, err in
                if let img { cont.resume(returning: img) }
                else { cont.resume(throwing: err ?? ToolError("Screenshot failed.")) }
            }
        }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            throw ToolError("Could not encode screenshot.")
        }
        // Snapshots come at the backing scale (2x on Retina): downscale to `maxWidth` pixels.
        let scale = min(1, maxWidth / CGFloat(cg.width))
        let pw = max(1, Int((CGFloat(cg.width) * scale).rounded()))
        let ph = max(1, Int((CGFloat(cg.height) * scale).rounded()))
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw ToolError("Could not encode screenshot.")
        }
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        guard let scaled = ctx.makeImage(),
              let jpeg = NSBitmapImageRep(cgImage: scaled).representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else {
            throw ToolError("Could not encode screenshot.")
        }
        return jpeg.base64EncodedString()
    }

    fileprivate func note(_ s: String) {
        pendingNotes.append(s)
        if pendingNotes.count > 10 { pendingNotes.removeFirst(pendingNotes.count - 10) }
    }

    // MARK: Injected JavaScript

    /// Defines `el` (the element for `ref`) or returns a not-found error.
    private static let lookupJS = #"""
    const m = window.__hearthRefs;
    let el = m && m.get(ref);
    if (!el || !el.isConnected) {
      el = document.querySelector('[data-hearth-ref="' + ref + '"]');
    }
    if (!el || !el.isConnected) return JSON.stringify({error: 'notfound'});
    try { el.scrollIntoView({block: 'center', inline: 'center'}); } catch (e) {}

    """#

    private static let clickJS = #"""
    const r = el.getBoundingClientRect();
    const opts = {bubbles: true, cancelable: true, composed: true, view: window,
      clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, button: 0};
    try { el.focus({preventScroll: true}); } catch (e) {}
    try {
      el.dispatchEvent(new PointerEvent('pointerdown', opts));
      el.dispatchEvent(new MouseEvent('mousedown', opts));
      el.dispatchEvent(new PointerEvent('pointerup', opts));
      el.dispatchEvent(new MouseEvent('mouseup', opts));
    } catch (e) {}
    if (typeof el.click === 'function') el.click();
    else el.dispatchEvent(new MouseEvent('click', opts));
    return JSON.stringify({ok: true});
    """#

    private static let typeJS = #"""
    const tag = el.tagName;
    const fire = (t, init) => el.dispatchEvent(new Event(t, Object.assign({bubbles: true}, init || {})));
    const key = (t) => el.dispatchEvent(new KeyboardEvent(t, {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true}));
    try { el.focus({preventScroll: true}); } catch (e) {}
    if (tag === 'SELECT') {
      const want = String(text).trim().toLowerCase();
      const opts = Array.from(el.options);
      let o = opts.find(o => o.text.trim().toLowerCase() === want || o.value.toLowerCase() === want)
           || opts.find(o => o.text.trim().toLowerCase().includes(want));
      if (!o) return JSON.stringify({error: 'No option matching "' + text + '". Options: ' + opts.map(o => o.text.trim()).slice(0, 30).join(' | ')});
      el.value = o.value;
      fire('input'); fire('change');
    } else if (tag === 'INPUT' || tag === 'TEXTAREA') {
      const t = (el.type || '').toLowerCase();
      if (['checkbox', 'radio', 'submit', 'button', 'reset', 'file', 'image'].includes(t))
        return JSON.stringify({error: 'Element ' + ref + ' is a ' + t + ' input; use browser_click instead.'});
      if (el.disabled || el.readOnly) return JSON.stringify({error: 'Element ' + ref + ' is disabled or read-only.'});
      const proto = tag === 'INPUT' ? HTMLInputElement.prototype : HTMLTextAreaElement.prototype;
      const setter = Object.getOwnPropertyDescriptor(proto, 'value').set;
      setter.call(el, '');
      setter.call(el, String(text));
      el.dispatchEvent(new InputEvent('input', {bubbles: true, composed: true, inputType: 'insertText', data: String(text)}));
      fire('change');
    } else if (el.isContentEditable) {
      const sel = window.getSelection();
      const range = document.createRange();
      range.selectNodeContents(el);
      sel.removeAllRanges(); sel.addRange(range);
      if (!document.execCommand('insertText', false, String(text))) {
        el.textContent = String(text);
        el.dispatchEvent(new InputEvent('input', {bubbles: true, composed: true, inputType: 'insertText', data: String(text)}));
      }
    } else {
      return JSON.stringify({error: 'Element ' + ref + ' (' + tag.toLowerCase() + ') is not a text field. Pick an input/textarea ref from the snapshot.'});
    }
    if (submit) {
      const down = key('keydown');
      key('keypress');
      key('keyup');
      if (down && tag !== 'TEXTAREA' && el.form) {
        const f = el.form;
        const btn = f.querySelector('button[type=submit], input[type=submit], button:not([type])');
        if (typeof f.requestSubmit === 'function') { try { f.requestSubmit(btn || undefined); } catch (e) { f.submit(); } }
        else f.submit();
      }
    }
    return JSON.stringify({ok: true});
    """#

    /// Walks the DOM in reading order, tags interactive elements with refs and returns compact text.
    private static let snapshotJS = #"""
    const LIMIT = Math.max(2000, maxChars) * 1.5;
    document.querySelectorAll('[data-hearth-ref]').forEach(e => e.removeAttribute('data-hearth-ref'));
    const refs = new Map();
    window.__hearthRefs = refs;
    let next = 1, size = 0, truncated = false;
    const out = [];
    let prefix = '';
    const push = (s) => {
      if (truncated) return;
      if (prefix && s.trim()) { const p = prefix; prefix = ''; out.push(p); size += p.length; }
      out.push(s); size += s.length; if (size > LIMIT) truncated = true;
    };
    const nl = () => { if (out.length && out[out.length - 1] !== '\n') push('\n'); };
    const clean = (s) => (s || '').replace(/\s+/g, ' ').trim();
    const short = (s, n) => { s = clean(s); return s.length > n ? s.slice(0, n - 1) + '…' : s; };
    const q = (s) => '"' + s.replace(/"/g, "'") + '"';
    const SKIP = new Set(['SCRIPT','STYLE','NOSCRIPT','TEMPLATE','HEAD','META','LINK','TITLE','svg','SVG','CANVAS','AUDIO','VIDEO','OBJECT','EMBED','MAP','DATALIST']);
    const IROLES = new Set(['button','link','checkbox','radio','tab','menuitem','menuitemcheckbox','menuitemradio','option','switch','combobox','textbox','searchbox','slider','spinbutton','treeitem']);
    const BLOCK = /^(block|flex|grid|list-item|table|table-row|table-caption|flow-root)/;

    function labelFor(el) {
      const doc = el.ownerDocument;
      let t = el.getAttribute('aria-label');
      if (!t && el.getAttribute('aria-labelledby')) {
        t = el.getAttribute('aria-labelledby').split(/\s+/).map(id => { const n = doc.getElementById(id); return n ? n.innerText || n.textContent : ''; }).join(' ');
      }
      if (!t && el.id) { try { const l = doc.querySelector('label[for="' + CSS.escape(el.id) + '"]'); if (l) t = l.innerText; } catch (e) {} }
      if (!t && el.closest) { const l = el.closest('label'); if (l && l !== el) t = l.innerText; }
      return short(t || '', 80);
    }

    function textOf(el) {
      let t = el.getAttribute('aria-label') || el.innerText || '';
      if (!clean(t)) {
        const img = el.querySelector && el.querySelector('img[alt]');
        t = (img && img.getAttribute('alt')) || el.getAttribute('title') || el.value || '';
      }
      return short(t, 100);
    }

    function isInteractive(el, tag, style) {
      if (tag === 'A') return el.hasAttribute('href');
      if (tag === 'BUTTON' || tag === 'SELECT' || tag === 'TEXTAREA' || tag === 'SUMMARY') return true;
      if (tag === 'INPUT') return (el.type || '').toLowerCase() !== 'hidden';
      const role = el.getAttribute('role');
      if (role && IROLES.has(role)) return true;
      if (el.isContentEditable && (!el.parentElement || !el.parentElement.isContentEditable)) return true;
      if (el.hasAttribute('onclick')) return true;
      return false;
    }

    function tagRef(el) {
      const n = next++;
      refs.set(n, el);
      try { el.setAttribute('data-hearth-ref', String(n)); } catch (e) {}
      return '[' + n + '] ';
    }

    function describe(el, tag) {
      const role = el.getAttribute('role');
      if (tag === 'INPUT') {
        const t = (el.type || 'text').toLowerCase();
        if (t === 'submit' || t === 'button' || t === 'reset' || t === 'image')
          return 'button ' + q(short(el.value || el.getAttribute('aria-label') || el.alt || t, 80));
        let s = 'input(' + t + ')';
        if (el.name) s += ' name=' + short(el.name, 40);
        const lab = labelFor(el); if (lab) s += ' ' + q(lab);
        if (el.placeholder) s += ' placeholder=' + q(short(el.placeholder, 60));
        if (t === 'checkbox' || t === 'radio') s += el.checked ? ' checked' : ' unchecked';
        else if (el.value && t !== 'password') s += ' value=' + q(short(el.value, 80));
        if (el.disabled) s += ' disabled';
        return s;
      }
      if (tag === 'TEXTAREA') {
        let s = 'textarea';
        if (el.name) s += ' name=' + short(el.name, 40);
        const lab = labelFor(el); if (lab) s += ' ' + q(lab);
        if (el.placeholder) s += ' placeholder=' + q(short(el.placeholder, 60));
        if (el.value) s += ' value=' + q(short(el.value, 120));
        return s;
      }
      if (tag === 'SELECT') {
        let s = 'select';
        const lab = labelFor(el) || short(el.name || '', 40); if (lab) s += ' ' + q(lab);
        const sel = el.options[el.selectedIndex];
        if (sel) s += ' selected=' + q(short(sel.text, 50));
        const opts = Array.from(el.options).slice(0, 15).map(o => short(o.text, 40));
        s += ' options: ' + opts.join(' | ') + (el.options.length > 15 ? ' | … (' + el.options.length + ' total)' : '');
        return s;
      }
      if (el.isContentEditable && tag !== 'A' && tag !== 'BUTTON') return 'textbox(editable) ' + q(labelFor(el) || short(el.innerText, 80));
      const kind = tag === 'A' ? (role && role !== 'link' ? role : 'link') : (tag === 'BUTTON' ? (role && role !== 'button' ? role : 'button') : (tag === 'SUMMARY' ? 'button' : (role || 'clickable')));
      let s = kind + ' ' + q(textOf(el));
      if (role === 'checkbox' || role === 'switch' || role === 'radio') s += el.getAttribute('aria-checked') === 'true' ? ' checked' : ' unchecked';
      if (el.getAttribute('aria-expanded')) s += el.getAttribute('aria-expanded') === 'true' ? ' expanded' : ' collapsed';
      if (tag === 'A' && !clean(textOf(el))) s += ' href=' + short(el.getAttribute('href'), 80);
      return s;
    }

    function walk(node) {
      if (truncated) return;
      if (node.nodeType === 3) {
        const t = node.nodeValue.replace(/\s+/g, ' ');
        if (t.trim()) push(t);
        return;
      }
      if (node.nodeType !== 1 && node.nodeType !== 11) return;
      if (node.nodeType === 11) { for (const c of node.childNodes) walk(c); return; }
      const el = node, tag = el.tagName;
      if (SKIP.has(tag) || el.hidden || el.getAttribute('aria-hidden') === 'true') return;
      const view = el.ownerDocument.defaultView;
      const style = view.getComputedStyle(el);
      if (style.display === 'none') return;
      if (style.display !== 'contents') {
        if (el.getClientRects().length === 0) return;
        const r = el.getBoundingClientRect();
        if ((r.width < 1 || r.height < 1) && style.overflow !== 'visible') return;
        if (r.width < 1 && r.height < 1 && el.children.length === 0) return;
      }
      if (style.visibility === 'hidden' || style.opacity === '0') {
        if (!el.querySelector('*')) return;
      }
      if (tag === 'IFRAME' || tag === 'FRAME') {
        let d = null;
        try { d = el.contentDocument; } catch (e) {}
        nl();
        if (d && d.body) { push('[frame]\n'); walk(d.body); nl(); push('[/frame]\n'); }
        else push('[iframe ' + short(el.getAttribute('title') || el.src || '', 80) + ' — cross-origin, contents not shown]\n');
        return;
      }
      if (tag === 'IMG') {
        const alt = clean(el.getAttribute('alt'));
        if (alt && el.width > 24) push(' [image: ' + short(alt, 80) + '] ');
        return;
      }
      const block = BLOCK.test(style.display) || tag === 'BR' || tag === 'HR';
      if (tag === 'BR') { push('\n'); return; }
      if (block) nl();
      if (isInteractive(el, tag, style) && style.visibility !== 'hidden') {
        const last = out.length ? out[out.length - 1] : '\n';
        if (!prefix && !/\s$/.test(last)) push(' ');
        push(tagRef(el) + describe(el, tag));
        if (block) nl(); else push(' ');
        // Buttons/links are fully described by their label; descend only into containers that
        // hold further interactive content (e.g. a link wrapping a card with inner buttons).
        if (tag === 'A' || tag === 'BUTTON' || tag === 'SUMMARY') {
          if (el.querySelector('input,select,textarea,button,a[href]')) for (const c of el.childNodes) if (c.nodeType === 1) walk(c);
        } else if (!['INPUT','SELECT','TEXTAREA'].includes(tag) && !el.isContentEditable) {
          if (el.querySelector('input,select,textarea,button,a[href],[role]')) for (const c of el.childNodes) if (c.nodeType === 1) walk(c);
        }
        return;
      }
      const h = /^H([1-6])$/.exec(tag);
      if (h) prefix = '#'.repeat(+h[1]) + ' ';
      else if (tag === 'LI') prefix = '- ';
      else if ((tag === 'TD' || tag === 'TH') && el.previousElementSibling) prefix = ' | ';
      for (const c of el.childNodes) walk(c);
      if (el.shadowRoot) walk(el.shadowRoot);
      if (h || tag === 'LI' || tag === 'TD' || tag === 'TH') prefix = '';
      if (block) nl();
    }

    if (document.body) walk(document.body);
    let text = out.join('').split('\n').map(l => l.replace(/[ \t]+/g, ' ').trim()).map(l => /^[-|#\s]*$/.test(l) ? '' : l).filter((l, i, a) => l || (i > 0 && a[i - 1])).join('\n');
    const se = document.scrollingElement || document.documentElement;
    const scroll = Math.round(window.scrollY) + '/' + Math.max(0, Math.round(se.scrollHeight - window.innerHeight)) + 'px (viewport ' + window.innerWidth + 'x' + window.innerHeight + ')';
    return JSON.stringify({text, truncated, count: next - 1, scroll});
    """#
}

// MARK: - WKNavigationDelegate

extension BrowserController: WKNavigationDelegate {
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navStarts += 1
        lastNavError = nil
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        navCommits += 1
        hasContent = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        navEnds += 1
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        navEnds += 1
        if !Self.isBenign(error) { lastNavError = error }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navEnds += 1
        if !Self.isBenign(error) { lastNavError = error }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        note("The page crashed and was reloaded.")
        webView.reload()
    }

    private static func isBenign(_ error: Error) -> Bool {
        let e = error as NSError
        if e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled { return true }
        // WebKitErrorFrameLoadInterruptedByPolicyChange (download / blocked scheme).
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return true }
        return false
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        let isMain = navigationAction.targetFrame?.isMainFrame ?? true
        if navigationAction.shouldPerformDownload {
            note("Download refused: \(navigationAction.request.url?.absoluteString ?? "") (downloads are disabled).")
            decisionHandler(.cancel)
            return
        }
        if ["http", "https", "about", "blob", "data"].contains(scheme) {
            if navigationAction.targetFrame == nil {
                // target=_blank: open in this same view.
                webView.load(navigationAction.request)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
            return
        }
        if scheme == "javascript" { decisionHandler(.allow); return }
        if isMain {
            note("Blocked navigation to \"\(scheme):\" link (\(navigationAction.request.url?.absoluteString.prefix(120) ?? "")).")
        }
        decisionHandler(.cancel)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        var isAttachment = false
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disp = http.value(forHTTPHeaderField: "Content-Disposition")?.lowercased(),
           disp.hasPrefix("attachment") {
            isAttachment = true
        }
        if navigationResponse.isForMainFrame && (isAttachment || !navigationResponse.canShowMIMEType) {
            let r = navigationResponse.response
            let name = r.suggestedFilename ?? r.url?.lastPathComponent ?? "file"
            note("Download refused: \(name) (\(r.mimeType ?? "unknown type")) from \(r.url?.absoluteString ?? "") — downloads are disabled.")
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }
}

// MARK: - WKUIDelegate

extension BrowserController: WKUIDelegate {
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Popups / target=_blank: load in the same view instead of a new window.
        if navigationAction.targetFrame == nil || navigationAction.targetFrame?.isMainFrame == false {
            if let url = navigationAction.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                webView.load(navigationAction.request)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        note("Page showed an alert: \"\(message.prefix(300))\" (dismissed).")
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        // A confirm() can guard something irreversible, so the user answers it, never the agent.
        let text = String(message.prefix(600))
        guard let window = webView.window, window !== parkingWindow, window.isVisible else {
            note("Page asked to confirm: \"\(text.prefix(300))\". It was cancelled because the browser pane is hidden; the user must open the browser pane to answer it.")
            completionHandler(false)
            return
        }
        let alert = NSAlert()
        alert.messageText = "This page asks you to confirm"
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            let ok = response == .alertFirstButtonReturn
            self?.note("Page asked to confirm: \"\(text.prefix(300))\" (the user answered \(ok ? "OK" : "Cancel")).")
            completionHandler(ok)
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        note("Page prompted: \"\(prompt.prefix(300))\" (answered with default \"\(defaultText ?? "")\").")
        completionHandler(defaultText ?? "")
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        // Only the user can pick files, and only when the pane is on screen.
        guard let window = webView.window, window !== parkingWindow else {
            note("Page asked for a file upload; the agent cannot choose files.")
            completionHandler(nil)
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.beginSheetModal(for: window) { resp in
            completionHandler(resp == .OK ? panel.urls : nil)
        }
    }
}
