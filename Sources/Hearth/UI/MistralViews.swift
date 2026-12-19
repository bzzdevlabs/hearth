import SwiftUI

/// One line saying that a Mistral model sends the work off the Mac. Shown under the prompt and in the Environment pane.
struct MistralNoticeLine: View {
    var body: some View {
        let offline = AppSettings.shared.v.offline
        Label(offline ? MistralClient.offlineRefusal : MistralClient.privacyNote, systemImage: offline ? "icloud.slash" : "icloud")
            .font(.caption)
            .foregroundStyle(offline ? Color.red : Color.orange)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .help("Mistral models run on Mistral's servers. Local models (Ollama, MLX) keep everything on this Mac.")
    }
}

enum MistralLabels {
    /// Appended to a model's name in pickers.
    static func suffix(_ tag: String) -> String { MistralClient.isMistral(tag) ? "  (cloud · Mistral)" : "" }
}

/// Settings → General → Mistral: the key (Keychain), a check against the API, and what is sent.
struct MistralSettingsSection: View {
    @State private var draft = ""
    @State private var message: (ok: Bool, text: String)?
    @State private var busy = false

    private var store: MistralStore { .shared }

    var body: some View {
        let settings = AppSettings.shared
        Section("Mistral (cloud)") {
            if MistralKey.fromEnvironment != nil {
                LabeledContent("API key") { Text("Set by MISTRAL_API_KEY for this launch").foregroundStyle(.secondary) }
            } else if store.hasKey {
                LabeledContent("API key") {
                    HStack {
                        Text("Stored in the Keychain").foregroundStyle(.secondary)
                        Button("Remove") {
                            Task {
                                busy = true
                                let error = await store.removeKey()
                                message = error.map { (false, $0) } ?? (true, "The key was removed from the Keychain.")
                                busy = false
                            }
                        }
                    }
                }
            } else {
                SecureField("API key", text: $draft, prompt: Text("Paste the key from console.mistral.ai"))
                    .onSubmit(save)
            }
            HStack {
                if !store.hasKey && MistralKey.fromEnvironment == nil {
                    Button("Save") { save() }.disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
                Button("Check") { check() }
                    .disabled(busy || settings.v.offline || (!store.hasKey && draft.trimmingCharacters(in: .whitespaces).isEmpty))
                    .help("Asks Mistral which models this key can use")
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                if let at = store.fetchedAt {
                    Text("\(store.models.count) models · listed \(at.formatted(.relative(presentation: .named)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let message {
                Text(message.text).font(.caption).foregroundStyle(message.ok ? Color.green : Color.red)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let error = store.lastError, store.hasKey {
                Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            Text(settings.v.offline
                 ? "Offline mode is on: Mistral models are not offered and nothing is sent to Mistral, not even a request for the model list."
                 : "With a key, Mistral's models appear in the model menus marked “cloud”. A session on one of them sends its conversation, the files the model reads and the results of its tools to Mistral's servers. The key stays in the macOS Keychain. Local models are never replaced by a Mistral model unless you choose one (also for the helper and subagents).")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: settings.v.offline) { _, _ in Task { await ModelStore.shared.refresh() } }
    }

    private func save() {
        let key = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        Task {
            busy = true
            if let error = await store.save(key: key) {
                message = (false, error)
            } else {
                draft = ""
                message = (true, "Saved in the Keychain.")
                if !AppSettings.shared.v.offline { message = await store.check(key: nil) }
            }
            busy = false
        }
    }

    private func check() {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            busy = true
            message = await store.check(key: typed.isEmpty ? nil : typed)
            if typed.isEmpty, message?.ok == true { await ModelStore.shared.refresh() }
            busy = false
        }
    }
}

/// The Models window's "Mistral" group: cloud models, so no download, delete, unload or memory figure.
struct MistralModelsSection: View {
    private var store: MistralStore { .shared }
    @State private var refreshing = false

    var body: some View {
        let offline = AppSettings.shared.v.offline
        if store.hasKey || offline && MistralKey.isSet {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("Mistral").font(.headline)
                    Text(offline ? "off: offline mode" : "cloud · \(store.models.count) model\(store.models.count == 1 ? "" : "s")")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        Task {
                            refreshing = true
                            _ = await store.list(force: true)
                            await ModelStore.shared.refresh()
                            refreshing = false
                        }
                    } label: {
                        if refreshing { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                    }
                    .buttonStyle(.borderless)
                    .disabled(offline || refreshing)
                    .help("Ask Mistral again which models the key can use")
                }
                if !offline { MistralNoticeLine() }
                if let error = store.lastError, !offline {
                    Text(error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
                if !offline, !store.models.isEmpty {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(store.models.enumerated()), id: \.element.id) { i, m in
                            if i > 0 { Divider() }
                            row(m)
                        }
                    }
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color(nsColor: .separatorColor).opacity(0.6)))
                }
            }
        }
    }

    private func row(_ m: MistralModel) -> some View {
        let tag = MistralClient.name(m.id)
        let caps = [m.tools ? "tools" : nil, m.reasoning ? "reasoning" : nil, m.vision ? "vision" : nil].compactMap { $0 }
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(ModelNames.display(tag)).font(.body.weight(.semibold)).help(tag)
                Label("cloud", systemImage: "icloud").font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.15)))
                if m.deprecation != nil {
                    Text("deprecated").font(.caption2).foregroundStyle(.orange)
                        .help("Mistral will retire this model: \(m.deprecation ?? "")")
                }
            }
            Text(m.id).font(.caption.monospaced()).foregroundStyle(.tertiary).textSelection(.enabled)
            Text(([Self.context(m.contextLength)] + caps).joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static func context(_ n: Int) -> String {
        n >= 1_000_000 ? "\(n / 1_000_000)M ctx" : n >= 1024 ? "\(n / 1024)K ctx" : "\(n) ctx"
    }
}
