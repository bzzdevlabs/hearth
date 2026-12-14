import AppKit
import SwiftUI
import WebKit

/// An HTML widget produced by the `show_widget` tool, rendered in an isolated web view that sizes
/// itself to its content.
struct WidgetView: View {
    let widget: WidgetPayload
    let onPrompt: (String) -> Void
    /// When set, the header shows a button that opens the widget in the artifacts pane.
    var onOpen: (() -> Void)? = nil
    @State private var height: CGFloat

    init(widget: WidgetPayload, onPrompt: @escaping (String) -> Void, onOpen: (() -> Void)? = nil) {
        self.widget = widget
        self.onPrompt = onPrompt
        self.onOpen = onOpen
        // Start at the last measured height, so a row that the lazy transcript re-creates while
        // scrolling does not grow from 80 pt and shift everything below it.
        _height = State(initialValue: WidgetHeights.get(widget.html) ?? 80)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.3.group").foregroundStyle(.secondary)
                Text(widget.title).font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                if let onOpen {
                    Button(action: onOpen) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption)
                            .frame(width: 22, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Open in the side pane")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            WidgetWebView(html: widget.html, height: $height, onPrompt: onPrompt)
                .frame(height: min(max(height, 40), 1400))
                .onChange(of: height) { WidgetHeights.set(widget.html, height) }
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// Last measured height of each widget (keyed by its HTML), kept for the life of the app.
@MainActor
enum WidgetHeights {
    private static var heights: [Int: CGFloat] = [:]
    static func get(_ html: String) -> CGFloat? { heights[html.hashValue] }
    static func set(_ html: String, _ h: CGFloat) {
        if heights.count > 500 { heights.removeAll() }
        heights[html.hashValue] = h
    }
}

/// Web view that lets the transcript scroll when the pointer is over it.
final class PassthroughScrollWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        nextResponder?.scrollWheel(with: event)
    }
}

private struct WidgetWebView: NSViewRepresentable {
    let html: String
    @Binding var height: CGFloat
    let onPrompt: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView {
        let config = HTMLSandbox.configuration()
        config.userContentController.add(WeakHandler(context.coordinator), name: "hearth")
        let view = PassthroughScrollWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        context.coordinator.load(html, in: view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.parent = self
        if context.coordinator.loaded != html { context.coordinator.load(html, in: view) }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "hearth")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: WidgetWebView
        var loaded: String?

        init(_ parent: WidgetWebView) { self.parent = parent }

        func load(_ html: String, in view: WKWebView) {
            loaded = html
            view.loadHTMLString(Self.page(html), baseURL: nil)
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            switch type {
            case "height":
                if let v = body["value"] as? Double, v > 0, abs(CGFloat(v) - parent.height) > 1 {
                    DispatchQueue.main.async { self.parent.height = CGFloat(v) }
                }
            case "prompt":
                if let text = body["text"] as? String, !text.isEmpty {
                    let clipped = String(text.prefix(4000))
                    DispatchQueue.main.async { self.parent.onPrompt(clipped) }
                }
            default: break
            }
        }

        /// Links open in the default browser; the widget itself never navigates away.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url {
                if ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }

        static func page(_ fragment: String) -> String {
            HTMLSandbox.widgetPage(fragment)
        }
    }
}

enum HTMLSandbox {
        static func widgetPage(_ fragment: String, scrollable: Bool = false) -> String {
            """
            <!doctype html><html><head><meta charset="utf-8">
            <meta name="viewport" content="width=device-width, initial-scale=1">
            <style>
            :root{color-scheme:light dark;--fg:#1d1d1f;--muted:#6e6e73;--bg:transparent;--card:#f2f2f4;--border:#d9d9de;--accent:#0a84ff}
            @media (prefers-color-scheme:dark){:root{--fg:#f5f5f7;--muted:#a1a1a6;--card:#2c2c2e;--border:#48484a;--accent:#0a84ff}}
            html,body{margin:0;background:transparent;color:var(--fg);font:13px/1.45 -apple-system,BlinkMacSystemFont,sans-serif}
            body{padding:12px;overflow:\(scrollable ? "auto" : "hidden")}
            table{border-collapse:collapse;width:100%}th,td{padding:5px 8px;border-bottom:1px solid var(--border);text-align:left}
            th{color:var(--muted);font-weight:600}a{color:var(--accent)}svg,img,canvas{max-width:100%}
            button,input,select{font:inherit}
            button{padding:4px 10px;border-radius:6px;border:1px solid var(--border);background:var(--card);color:var(--fg);cursor:pointer}
            </style>
            <script>
            function sendPrompt(t){var h=window.webkit&&window.webkit.messageHandlers.hearth;if(h)h.postMessage({type:'prompt',text:String(t)})}
            (function(){
              var last=0;
              function report(){var h=Math.ceil(document.body.getBoundingClientRect().height);var m=window.webkit&&window.webkit.messageHandlers.hearth;
                if(m&&h!==last){last=h;m.postMessage({type:'height',value:h})}}
              window.addEventListener('load',function(){report();new ResizeObserver(report).observe(document.body);setTimeout(report,300)});
            })();
            </script></head><body>\(fragment)</body></html>
            """
        }

    /// Configuration shared by widgets and HTML previews: no persistent storage, no base URL
    /// (so no access to local files), no pop-up windows.
    static func configuration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        return config
    }
}

/// A full HTML document (a file the agent wrote, or a widget opened in the side pane), shown with the
/// same isolation as widgets: non-persistent data store, `about:blank` origin without file access,
/// links open in the default browser, and the page can never navigate away from the content.
struct IsolatedHTMLView: NSViewRepresentable {
    let html: String
    /// For widgets: receives `sendPrompt(text)` calls.
    var onPrompt: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = HTMLSandbox.configuration()
        if onPrompt != nil {
            config.userContentController.add(WeakHandler(context.coordinator), name: "hearth")
        }
        context.coordinator.onPrompt = onPrompt
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        context.coordinator.load(html, in: view)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.onPrompt = onPrompt
        if context.coordinator.loaded != html { context.coordinator.load(html, in: view) }
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "hearth")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var loaded: String?
        var onPrompt: ((String) -> Void)?

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], body["type"] as? String == "prompt",
                  let text = body["text"] as? String, !text.isEmpty else { return }
            let clipped = String(text.prefix(4000))
            DispatchQueue.main.async { self.onPrompt?(clipped) }
        }

        func load(_ html: String, in view: WKWebView) {
            loaded = html
            view.loadHTMLString(html, baseURL: nil)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            let url = action.request.url
            let scheme = url?.scheme?.lowercased() ?? ""
            if action.navigationType == .linkActivated {
                if let url, ["http", "https", "mailto"].contains(scheme) { NSWorkspace.shared.open(url) }
                decisionHandler(.cancel)
                return
            }
            // The initial load (about:blank) and in-page anchors only; never another document.
            let isMain = action.targetFrame?.isMainFrame ?? true
            if isMain {
                let sameDoc = url?.absoluteString.hasPrefix("about:blank") ?? true
                decisionHandler(sameDoc ? .allow : .cancel)
                return
            }
            // Sub-frames: inline content only.
            decisionHandler(["about", "data", "blob", "srcdoc"].contains(scheme) ? .allow : .cancel)
        }
    }
}

/// Breaks the retain cycle between WKUserContentController and its handler.
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
