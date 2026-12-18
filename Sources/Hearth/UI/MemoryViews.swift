import AppKit
import SwiftUI

/// Settings tab for the memories the model has saved: read, edit, add, delete.
struct MemorySettings: View {
    /// What the editor on the right holds. `original` is the memory it was opened from, if any.
    private struct Draft {
        var scope: MemoryScope
        var original: Memory?
        var name = ""
        var description = ""
        var body = ""
    }

    @State private var draft: Draft?
    @State private var error: String?
    private var store: MemoryStore { MemoryStore.shared }

    var body: some View {
        @Bindable var settings = AppSettings.shared
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Let the model remember things between sessions", isOn: $settings.v.memoryEnabled)
            HStack(alignment: .top, spacing: 12) {
                list.frame(width: 210)
                Divider()
                editor.frame(maxWidth: .infinity)
            }
            HStack {
                Text("Memories are Markdown files you can also edit in any editor.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Show in Finder") {
                    try? FileManager.default.createDirectory(at: MemoryStore.root, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(MemoryStore.root)
                }
            }
        }
        .padding(20)
    }

    private var projectsWithMemories: [Project] {
        ProjectStore.shared.sorted.filter { !store.list(.project($0.id)).isEmpty }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            List {
                group("Global", .global)
                ForEach(projectsWithMemories) { group($0.name, .project($0.id)) }
            }
            .listStyle(.bordered)
            Menu("Add…") {
                Button("Global") { open(Draft(scope: .global)) }
                ForEach(ProjectStore.shared.sorted) { p in Button(p.name) { open(Draft(scope: .project(p.id))) } }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func group(_ title: String, _ scope: MemoryScope) -> some View {
        Section(title) {
            let items = store.list(scope)
            if items.isEmpty { Text("Nothing saved.").font(.callout).foregroundStyle(.tertiary) }
            ForEach(items) { m in
                Button { open(Draft(scope: scope, original: m, name: m.name, description: m.description, body: m.body)) } label: {
                    Text(m.name).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fontWeight(draft?.original?.id == m.id ? .semibold : .regular)
            }
        }
    }

    @ViewBuilder
    private var editor: some View {
        if draft != nil {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Name", text: Binding(get: { draft?.name ?? "" }, set: { draft?.name = $0 }))
                TextField("One-line description", text: Binding(get: { draft?.description ?? "" }, set: { draft?.description = $0 }))
                TextEditor(text: Binding(get: { draft?.body ?? "" }, set: { draft?.body = $0 }))
                    .font(.body)
                    .border(Color.secondary.opacity(0.3))
                HStack {
                    Text("\(draft?.body.count ?? 0) / \(MemoryStore.maxBody)")
                        .font(.caption).monospacedDigit()
                        .foregroundStyle((draft?.body.count ?? 0) > MemoryStore.maxBody ? .red : .secondary)
                    if let error { Text(error).font(.caption).foregroundStyle(.red).lineLimit(2) }
                    Spacer()
                    if let original = draft?.original {
                        Button("Delete", role: .destructive) {
                            store.delete(original)
                            draft = nil
                        }
                    }
                    Button("Save") { save() }.keyboardShortcut(.defaultAction)
                }
            }
        } else {
            Text("Select a memory to read or edit it.").foregroundStyle(.tertiary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func open(_ d: Draft) {
        error = nil
        draft = d
    }

    private func save() {
        guard let d = draft else { return }
        do {
            let saved = try store.save(scope: d.scope, name: d.name, description: d.description, body: d.body)
            // Renaming writes a new file, so the old one goes.
            if let old = d.original, old.slug != saved.slug { store.delete(old) }
            error = nil
            draft = Draft(scope: d.scope, original: saved, name: saved.name, description: saved.description, body: saved.body)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
