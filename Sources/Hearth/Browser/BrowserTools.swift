import Foundation

/// Tools that drive the session's integrated browser (the same web view the user sees).
enum BrowserTools {
    static let all: [AgentTool] = [NavigateTool(), SnapshotTool(), ClickTool(), TypeTool()]

    /// Read a ref that may arrive as 12, "12", "[12]" or "ref 12".
    static func ref(_ args: JSONValue) -> Int? {
        for key in ["ref", "element", "id", "index"] {
            if let n = args.int(key) { return n }
            if let s = args.string(key) {
                let digits = s.drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber })
                if let n = Int(digits) { return n }
            }
        }
        return nil
    }

    static func quoted(_ s: String, _ max: Int = 40) -> String {
        let t = s.count > max ? String(s.prefix(max - 1)) + "…" : s
        return "“\(t)”"
    }

    struct NavigateTool: AgentTool {
        let name = "browser_navigate"
        let summary = "Open a URL in the browser and return the page as text. Links, buttons and fields are tagged [n]; use those numbers with browser_click and browser_type."
        let parameters = JSONValue.schema([
            ("url", "string", "The address to open, e.g. https://example.com"),
        ], required: ["url"])
        let risk = ToolRisk.browser
        let group = ToolGroup.browser

        func preview(_ args: JSONValue) -> String {
            "Open \(args.string("url") ?? args.string("href") ?? "?")"
        }

        func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
            guard let url = args.string("url") ?? args.string("href") ?? args.string("link"),
                  !url.trimmingCharacters(in: .whitespaces).isEmpty else {
                throw ToolError("Missing \"url\".")
            }
            let browser = await ctx.browser()
            try await browser.navigate(url)
            return ToolOutput(try await browser.snapshot(maxChars: 10_000))
        }
    }

    struct SnapshotTool: AgentTool {
        let name = "browser_snapshot"
        let summary = "Read the current browser page as text with [n] refs for links, buttons and fields. Set screenshot=true to also get an image of the visible part."
        let parameters = JSONValue.schema([
            ("screenshot", "boolean", "Also attach a screenshot of the visible page (default false)"),
        ], required: [])
        let risk = ToolRisk.browser
        let group = ToolGroup.browser

        func preview(_ args: JSONValue) -> String {
            args.bool("screenshot") == true ? "Read the page and take a screenshot" : "Read the current page"
        }

        func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
            let browser = await ctx.browser()
            let text = try await browser.snapshot(maxChars: 10_000)
            var images: [String] = []
            if args.bool("screenshot") == true {
                images.append(try await browser.screenshot(maxWidth: 1280))
            }
            return ToolOutput(text, images: images)
        }
    }

    struct ClickTool: AgentTool {
        let name = "browser_click"
        let summary = "Click a link, button or other element by its [n] ref from the latest snapshot. Returns the page after the click."
        let parameters = JSONValue.schema([
            ("ref", "integer", "The element number shown as [n] in the snapshot"),
        ], required: ["ref"])
        let risk = ToolRisk.browser
        let group = ToolGroup.browser

        func preview(_ args: JSONValue) -> String {
            "Click element \(BrowserTools.ref(args).map(String.init) ?? "?")"
        }

        func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
            guard let ref = BrowserTools.ref(args) else {
                throw ToolError("Missing \"ref\" (the [n] number from the snapshot).")
            }
            let browser = await ctx.browser()
            try await browser.click(ref: ref)
            return ToolOutput(try await browser.snapshot(maxChars: 6_000))
        }
    }

    struct TypeTool: AgentTool {
        let name = "browser_type"
        let summary = "Type text into a field by its [n] ref (replaces what is there; for a select, picks the matching option). Set submit=true to press Enter. Returns the page afterwards."
        let parameters = JSONValue.schema([
            ("ref", "integer", "The field number shown as [n] in the snapshot"),
            ("text", "string", "Text to enter"),
            ("submit", "boolean", "Press Enter / submit the form after typing (default false)"),
        ], required: ["ref", "text"])
        let risk = ToolRisk.browser
        let group = ToolGroup.browser

        func preview(_ args: JSONValue) -> String {
            let text = args.string("text") ?? args.string("value") ?? ""
            let ref = BrowserTools.ref(args).map(String.init) ?? "?"
            return "Type \(BrowserTools.quoted(text)) into element \(ref)" + (args.bool("submit") == true ? " and submit" : "")
        }

        func run(_ args: JSONValue, _ ctx: ToolContext) async throws -> ToolOutput {
            guard let ref = BrowserTools.ref(args) else {
                throw ToolError("Missing \"ref\" (the [n] number from the snapshot).")
            }
            guard let text = args.string("text") ?? args.string("value") ?? args.string("query") else {
                throw ToolError("Missing \"text\".")
            }
            let submit = args.bool("submit") ?? args.bool("enter") ?? false
            let browser = await ctx.browser()
            try await browser.type(ref: ref, text: text, submit: submit)
            return ToolOutput(try await browser.snapshot(maxChars: 6_000))
        }
    }
}
