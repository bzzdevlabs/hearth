import AppKit
import SwiftUI

/// Settings tab listing the projects.
struct ProjectSettings: View {
    @State private var editing: Project?
    private var store: ProjectStore { ProjectStore.shared }

    var body: some View {
        Form {
            Section {
                if store.projects.isEmpty {
                    Text("No projects yet.").foregroundStyle(.secondary)
                }
                ForEach(store.sorted) { p in
                    LabeledContent {
                        Button("Edit…") { editing = p }
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.name)
                            Text(p.folder.isEmpty ? "Default folder" : p.folder.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                    }
                }
                Button("New Project…") { editing = Project() }
            } footer: {
                Text("A project is a place to start sessions in: its folder, model, settings and instructions are applied when you start a session from it in the sidebar.")
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
        .sheet(item: $editing) { ProjectEditor(project: $0) }
    }
}

/// Create, edit or delete one project.
struct ProjectEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: Project
    @State private var confirmDelete = false
    private let isNew: Bool
    private var models: ModelStore { ModelStore.shared }

    init(project: Project) {
        _draft = State(initialValue: project)
        isNew = ProjectStore.shared.project(id: project.id) == nil
    }

    private var trimmedName: String { draft.name.trimmingCharacters(in: .whitespaces) }
    private var nameTaken: Bool {
        guard let other = ProjectStore.shared.named(trimmedName) else { return false }
        return other.id != draft.id
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $draft.name)
                    if nameTaken { Text("Another project already has this name.").font(.caption).foregroundStyle(.red) }
                    LabeledContent("Folder") {
                        HStack {
                            Text(draft.folder.isEmpty ? "Default" : draft.folder.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
                                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            Button("Choose…") { chooseFolder() }
                            if !draft.folder.isEmpty { Button("Clear") { draft.folder = "" } }
                        }
                    }
                    Picker("Model", selection: $draft.model) {
                        Text("App default").tag("")
                        if !draft.model.isEmpty, !models.installed.contains(where: { $0.name == draft.model }) {
                            Text("\(ModelNames.display(draft.model)) (not installed)").tag(draft.model)
                        }
                        ForEach(models.installed) { Text(ModelNames.display($0.name)).tag($0.name) }
                    }
                    Picker("Reasoning", selection: $draft.effort) {
                        Text("App default").tag(Effort?.none)
                        ForEach(Effort.allCases) { Text($0.label).tag(Effort?.some($0)) }
                    }
                    Picker("Permissions", selection: $draft.permissionMode) {
                        Text("App default").tag(PermissionMode?.none)
                        ForEach(PermissionMode.allCases) { Text($0.label).tag(PermissionMode?.some($0)) }
                    }
                    Toggle("Tools: app default", isOn: Binding(
                        get: { draft.enabledGroups == nil },
                        set: { draft.enabledGroups = $0 ? nil : AppSettings.shared.v.defaultGroups }))
                    if let groups = draft.enabledGroups {
                        LabeledContent("Tools") {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(ToolGroup.allCases) { g in
                                    Toggle(g.label, isOn: Binding(
                                        get: { groups.contains(g) },
                                        set: { on in
                                            var next = groups.filter { $0 != g }
                                            if on { next.append(g) }
                                            draft.enabledGroups = next
                                        }))
                                    .toggleStyle(.checkbox)
                                }
                            }
                        }
                    }
                }
                Section("Instructions") {
                    TextEditor(text: $draft.instructions)
                        .font(.body)
                        .frame(height: 110)
                    Text("The model always gets this text in this project, at the end of its system prompt.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if !isNew {
                    Button("Delete", role: .destructive) { confirmDelete = true }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    draft.name = trimmedName
                    ProjectStore.shared.save(draft)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty || nameTaken)
            }
            .padding(12)
        }
        .frame(width: 520, height: 560)
        .confirmationDialog("Delete “\(draft.name)”?", isPresented: $confirmDelete) {
            Button("Delete project", role: .destructive) {
                ProjectStore.shared.delete(draft)
                dismiss()
            }
        } message: {
            Text("Its sessions are kept, outside any project.")
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url { draft.folder = url.path }
    }
}
