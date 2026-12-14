import AppKit
import SwiftUI
import WebKit

/// The integrated browser pane: a compact toolbar above the session's shared web view.
struct BrowserPane: View {
    let controller: BrowserController

    init(controller: BrowserController) {
        self.controller = controller
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            ZStack(alignment: .top) {
                WebViewHost(controller: controller)
                if !controller.hasContent && !controller.isLoading {
                    emptyState
                }
                if controller.isLoading {
                    GeometryReader { geo in
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: geo.size.width * max(0.05, controller.estimatedProgress), height: 2)
                            .animation(.easeOut(duration: 0.2), value: controller.estimatedProgress)
                    }
                    .frame(height: 2)
                    .allowsHitTesting(false)
                }
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            Button { controller.goBack() } label: { Image(systemName: "chevron.left") }
                .disabled(!controller.canGoBack)
                .help("Back")
            Button { controller.goForward() } label: { Image(systemName: "chevron.right") }
                .disabled(!controller.canGoForward)
                .help("Forward")
            Button {
                if controller.isLoading { controller.stop() } else { controller.reload() }
            } label: {
                Image(systemName: controller.isLoading ? "xmark" : "arrow.clockwise")
            }
            .disabled(!controller.hasContent && !controller.isLoading)
            .help(controller.isLoading ? "Stop" : "Reload")
            URLField(text: controller.urlString) { controller.load(userInput: $0) }
                .frame(height: 22)
        }
        .buttonStyle(.borderless)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "safari")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text("Browser")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Type an address or search above, or ask the agent to browse.\nYou and the agent share this page.")
                .font(.callout)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// Hosts the controller's single `WKWebView`. The web view is moved into this container rather
/// than recreated, so it survives SwiftUI view re-creation and is never reloaded by showing/hiding.
private struct WebViewHost: NSViewRepresentable {
    let controller: BrowserController

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        controller.attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if controller.webView.superview !== container {
            controller.attach(to: container)
        }
    }

    static func dismantleNSView(_ container: NSView, coordinator: ()) {
        for case let wv as WKWebView in container.subviews {
            if let c = wv.navigationDelegate as? BrowserController {
                c.detach(from: container)
            } else {
                wv.removeFromSuperview()
            }
        }
    }
}

/// URL bar: shows the current URL, selects everything on focus, loads on Return.
private struct URLField: NSViewRepresentable {
    let text: String
    let onSubmit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSubmit: onSubmit) }

    func makeNSView(context: Context) -> SelectAllTextField {
        let f = SelectAllTextField()
        f.placeholderString = "Search or enter address"
        f.bezelStyle = .roundedBezel
        f.controlSize = .small
        f.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        f.lineBreakMode = .byTruncatingTail
        f.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.delegate = context.coordinator
        f.stringValue = text
        return f
    }

    func updateNSView(_ f: SelectAllTextField, context: Context) {
        context.coordinator.onSubmit = onSubmit
        // Do not overwrite what the user is typing.
        if f.currentEditor() == nil, f.stringValue != text {
            f.stringValue = text
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var onSubmit: (String) -> Void
        init(onSubmit: @escaping (String) -> Void) { self.onSubmit = onSubmit }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                onSubmit(control.stringValue)
                control.window?.makeFirstResponder(nil)
                return true
            }
            if selector == #selector(NSResponder.cancelOperation(_:)) {
                control.window?.makeFirstResponder(nil)
                return true
            }
            return false
        }
    }
}

private final class SelectAllTextField: NSTextField {
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok {
            DispatchQueue.main.async { [weak self] in self?.currentEditor()?.selectAll(nil) }
        }
        return ok
    }

    override func mouseDown(with event: NSEvent) {
        let wasEditing = currentEditor() != nil
        super.mouseDown(with: event)
        if !wasEditing { currentEditor()?.selectAll(nil) }
    }
}
