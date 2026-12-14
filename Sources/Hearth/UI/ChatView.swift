import AppKit
import SwiftUI

/// Transcript + approvals + composer for one session.
struct ChatView: View {
    @Bindable var session: Session
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            if session.messages.isEmpty && session.live == nil {
                EmptyChatView(session: session)
            } else {
                TranscriptView(session: session)
            }
            VStack(spacing: 8) {
                if let error = session.errorText {
                    ErrorBanner(text: error) { session.errorText = nil }
                }
                ForEach(session.approvals) { approval in
                    ApprovalCard(approval: approval) { session.resolve(approval, $0) }
                }
                ComposerView(session: session)
            }
            .frame(maxWidth: 820)
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

// MARK: - Transcript

private struct TranscriptView: View {
    let session: Session

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(session.messages) { message in
                        if !message.hidden && message.role != .tool && message.role != .system {
                            MessageRow(message: message, session: session)
                                .equatable()
                        }
                    }
                    LiveRow(session: session)
                    Color.clear.frame(height: 1).id("bottom")
                }
                .frame(maxWidth: 820, alignment: .leading)
                .padding(.horizontal, 22)
                .padding(.vertical, 18)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: session.messages.count) {
                if session.messages.last?.role == .user {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
        }
    }
}

/// The message being generated. Its own view so streaming re-renders only this row.
private struct LiveRow: View {
    let session: Session

    var body: some View {
        if let live = session.live {
            VStack(alignment: .leading, spacing: 10) {
                AssistantBody(message: live, session: session, streaming: true)
                if session.state == .running {
                    HStack(spacing: 7) {
                        ProgressView().controlSize(.small).scaleEffect(0.75)
                        Text(session.statusText.isEmpty ? "Working…" : session.statusText)
                            .lineLimit(1)
                        if let start = session.liveStartedAt, session.liveTokens > 8 {
                            let rate = Double(session.liveTokens) / max(Date().timeIntervalSince(start), 0.2)
                            Text(String(format: "· %.0f tok/s", rate)).monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        } else if session.state == .running {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small).scaleEffect(0.75)
                Text(session.statusText.isEmpty ? "Working…" : session.statusText)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

struct MessageRow: View, Equatable {
    let message: ChatMessage
    let session: Session

    static func == (a: MessageRow, b: MessageRow) -> Bool { a.message == b.message }

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 6) {
                    if !message.images.isEmpty { ImageStrip(images: message.images) }
                    if !message.content.isEmpty {
                        Text(message.content)
                            .textSelection(.enabled)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 9)
                            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.07)))
                    }
                }
            }
        default:
            AssistantBody(message: message, session: session, streaming: false)
        }
    }
}

private struct AssistantBody: View {
    let message: ChatMessage
    let session: Session
    let streaming: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !message.thinking.isEmpty {
                ThinkingView(text: message.thinking, active: streaming && message.content.isEmpty && message.toolCalls.isEmpty)
            }
            if !message.content.isEmpty {
                MarkdownView(message.content, streaming: streaming)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(message.toolCalls) { call in
                ToolCallCard(call: call, session: session)
            }
            if !streaming, let s = message.stats, message.toolCalls.isEmpty, s.outputTokens > 0 {
                Text(String(format: "%d tokens · %.0f tok/s · %.1fs", s.outputTokens, s.tokensPerSecond, s.totalSeconds))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ThinkingView: View {
    let text: String
    let active: Bool
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                expanded.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                    Text(active ? "Reasoning…" : "Reasoning")
                    if !expanded {
                        Text(preview).lineLimit(1).foregroundStyle(.tertiary)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded {
                Text(text.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .padding(.leading, 10)
                    .overlay(alignment: .leading) { Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 2) }
            }
        }
    }

    private var preview: String {
        // Show the tail while it streams, so the line visibly moves.
        let t = text.suffix(140).replacingOccurrences(of: "\n", with: " ")
        return active ? "…" + t.suffix(90) : String(text.prefix(90)).replacingOccurrences(of: "\n", with: " ")
    }
}

private struct ImageStrip: View {
    let images: [String]
    var body: some View {
        HStack(spacing: 6) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, b64 in
                if let img = ImageUtil.image(base64: b64) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 96, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }
}

// MARK: - Tool call card

struct ToolCallCard: View {
    let call: ToolCall
    let session: Session
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                Button { expanded.toggle() } label: { header }
                    .buttonStyle(.plain)
                if expanded { details }
            }
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.035)))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))

            if let widget = call.widget {
                WidgetView(widget: widget) { prompt in
                    session.draft = prompt
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: ToolRegistry.find(call.name)?.group.symbol ?? "wrench.and.screwdriver")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 16)
            Text(call.label ?? call.preview ?? call.name)
                .font(.callout)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            if let d = call.duration, d >= 0.1 {
                Text(d < 10 ? String(format: "%.1fs", d) : String(format: "%.0fs", d))
                    .font(.caption2).monospacedDigit().foregroundStyle(.tertiary)
            }
            status
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var status: some View {
        switch call.status {
        case .pending: Image(systemName: "circle.dotted").foregroundStyle(.tertiary).font(.caption)
        case .awaitingApproval: Image(systemName: "hand.raised.fill").foregroundStyle(.orange).font(.caption)
        case .running: ProgressView().controlSize(.small).scaleEffect(0.65).frame(width: 14, height: 14)
        case .done: Image(systemName: "checkmark").foregroundStyle(.green).font(.caption.weight(.semibold))
        case .failed: Image(systemName: "xmark").foregroundStyle(.red).font(.caption.weight(.semibold))
        case .denied: Image(systemName: "nosign").foregroundStyle(.secondary).font(.caption)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Group {
                Text(call.name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                if call.label != nil, let p = call.preview {
                    Text(p).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Text(call.arguments.jsonString(pretty: true).clipped(4000))
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                if let result = call.result {
                    Text("Result").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ScrollView {
                        Text(result.clipped(12_000))
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 220)
                }
            }
            .padding(.horizontal, 10)
        }
        .padding(.bottom, 9)
    }
}

// MARK: - Approval

struct ApprovalCard: View {
    let approval: PendingApproval
    let decide: (ApprovalDecision) -> Void
    @State private var showDetail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 3) {
                    Text(approval.agentLabel.map { "Subagent “\($0)” wants to:" } ?? "The agent wants to:")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(approval.preview)
                        .font(.callout.weight(.medium))
                        .lineLimit(3)
                        .textSelection(.enabled)
                }
                Spacer()
                Text(riskLabel)
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Capsule().fill(riskColor.opacity(0.15)))
                    .foregroundStyle(riskColor)
            }
            if showDetail {
                ScrollView {
                    Text(approval.detail.clipped(6000))
                        .font(.system(size: 11.5, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            }
            HStack(spacing: 8) {
                Button(showDetail ? "Hide details" : "Details") { showDetail.toggle() }
                    .buttonStyle(.link).font(.caption)
                Spacer()
                Button("Deny") { decide(.deny) }
                    .keyboardShortcut(.cancelAction)
                Button("Always allow \(approval.toolName)") { decide(.allowAlways) }
                    .help("Allow this tool for the rest of this session")
                Button("Allow once") { decide(.allowOnce) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.small)
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.07)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.35)))
    }

    private var riskLabel: String {
        switch approval.risk {
        case .safe: return "Safe"
        case .read: return "Reads files"
        case .write: return "Changes files"
        case .execute: return "Runs code"
        case .network: return "Uses the internet"
        case .browser: return "Uses the browser"
        }
    }

    private var riskColor: Color {
        switch approval.risk {
        case .execute: return .red
        case .write: return .orange
        default: return .blue
        }
    }
}

private struct ErrorBanner: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(text).font(.callout).textSelection(.enabled)
            Spacer()
            Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(.plain).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.red.opacity(0.08)))
    }
}

// MARK: - Empty state

private struct EmptyChatView: View {
    let session: Session
    @Environment(\.openWindow) private var openWindow

    private let suggestions = [
        ("folder", "Summarise what is in my working folder"),
        ("globe", "Search the web for this week's top AI news and summarise it"),
        ("safari", "Open wikipedia.org in the browser and find the article about lighthouses"),
        ("chart.bar", "Show me a widget comparing the planets by diameter"),
    ]

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "flame")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.orange)
            Text("What should we work on?")
                .font(.title2.weight(.semibold))
            if ModelStore.shared.serverState != nil && ModelStore.shared.installed.isEmpty {
                VStack(spacing: 8) {
                    Text("No model is installed yet.").foregroundStyle(.secondary)
                    Button("Choose a model to download…") { openWindow(id: "models") }
                        .buttonStyle(.borderedProminent)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(suggestions, id: \.1) { icon, text in
                        Button {
                            session.draft = text
                        } label: {
                            HStack(spacing: 9) {
                                Image(systemName: icon).frame(width: 18).foregroundStyle(.secondary)
                                Text(text)
                                Spacer()
                            }
                            .padding(.horizontal, 11)
                            .padding(.vertical, 7)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.04)))
                    }
                }
                .frame(maxWidth: 440)
            }
            Spacer()
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}
