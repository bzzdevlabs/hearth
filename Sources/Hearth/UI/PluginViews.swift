import AppKit
import SwiftUI

/// What Hearth shows for an MCP server of a plugin: not started, running with its tools, failed and why.
enum PluginMCPStatus {
    @MainActor
    static func text(for server: PluginMCPServer) -> String { MCPManager.shared.status(for: server) }
}

/// Settings tab listing the marketplaces and plugins added from the command line. Read-only.
struct PluginSettings: View {
    @State private var selected: String?
    private var store: PluginStore { PluginStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                list.frame(width: 230)
                Divider()
                detail.frame(maxWidth: .infinity, alignment: .topLeading)
            }
            commands
        }
        .padding(20)
        .onAppear { store.reload() }
    }

    private var list: some View {
        List(selection: $selected) {
            Section("Marketplaces") {
                if store.marketplaces.isEmpty { Text("None added.").font(.callout).foregroundStyle(.tertiary) }
                ForEach(store.marketplaces) { m in
                    let count = (try? store.manifest(of: m).get().entries.count) ?? 0
                    VStack(alignment: .leading, spacing: 1) {
                        Text(m.name).lineLimit(1)
                        Text("\(m.source) · \(count) plugin\(count == 1 ? "" : "s")")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                }
            }
            Section("Installed") {
                if store.installed.isEmpty { Text("Nothing installed.").font(.callout).foregroundStyle(.tertiary) }
                ForEach(store.installed) { p in
                    HStack(spacing: 6) {
                        Image(systemName: p.enabled ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(p.enabled ? Color.green : Color.secondary)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.name).lineLimit(1)
                            Text("\(p.version) · \(p.marketplace)\(p.enabled ? "" : " · disabled")").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    .tag(p.id)
                }
            }
        }
        .listStyle(.bordered)
    }

    @ViewBuilder
    private var detail: some View {
        if let id = selected, let p = store.installed.first(where: { $0.id == id }) {
            let c = store.components(of: p)
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(p.id).font(.headline)
                    Text("\(p.version) · \(p.enabled ? "enabled" : "disabled")").font(.caption).foregroundStyle(.secondary)
                    group("Skills · used", c.skills.map { ($0.name, $0.modelInvocable ? $0.description : "\($0.description) (only when asked for)") })
                    group("Commands · used", c.commands.map { ("/\(p.name):\($0.name) \($0.argumentHint)", $0.description) })
                    mcp(c.mcpServers)
                    group("Agents · not used by Hearth yet", c.agents.map { ($0.name, $0.description) })
                    group("Hooks · not used by Hearth yet", c.hooks.map { ($0, "") })
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Select a plugin to see what it contains.").foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ items: [(String, String)]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title.uppercased()).font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.0).font(.callout.weight(.medium))
                        if !item.1.isEmpty { Text(item.1).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func mcp(_ servers: [PluginMCPServer]) -> some View {
        if !servers.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text("MCP SERVERS · started by the first session that runs").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(servers, id: \.name) { s in
                    let tools = MCPManager.shared.toolNames(for: s)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.name).font(.callout.weight(.medium))
                        Text(PluginMCPStatus.text(for: s)).font(.caption).foregroundStyle(.secondary).lineLimit(3).textSelection(.enabled)
                        Text(s.commandLine).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                        if !tools.isEmpty {
                            Text("Tools: " + tools.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                        }
                    }
                }
                if let note = MCPManager.shared.overLimitNote { Text(note).font(.caption).foregroundStyle(.orange) }
            }
        }
    }

    private var commands: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Plugins are added from the command line:").font(.caption).foregroundStyle(.secondary)
            Text("Hearth plugin marketplace add <folder | owner/repo | git URL>\nHearth plugin install <name>@<marketplace>")
                .font(.caption.monospaced()).textSelection(.enabled)
            HStack {
                Text("Installing a plugin means trusting its author.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Show in Finder") {
                    try? FileManager.default.createDirectory(at: PluginStore.root, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(PluginStore.root)
                }
            }
        }
    }
}
