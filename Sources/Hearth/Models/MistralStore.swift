import Foundation
import Observation

/// The Mistral models the key can use, fetched once per launch (and again on demand). Nothing is fetched while
/// offline mode is on or without a key.
@MainActor @Observable final class MistralStore {
    static let shared = MistralStore()

    private(set) var models: [MistralModel] = []
    private(set) var fetchedAt: Date?
    /// Last fetch error, said for a person.
    private(set) var lastError: String?
    private(set) var loading = false
    /// Mirrors MistralKey.isSet, so views update when the key is added or removed.
    private(set) var hasKey = MistralKey.isSet

    /// Mistral models as ModelStore lists them: cached for the launch unless `force`.
    func list(force: Bool = false) async -> [MistralModel] {
        hasKey = MistralKey.isSet
        guard !AppSettings.shared.v.offline, hasKey else { return [] }
        if fetchedAt != nil, !force { return models }
        if loading {
            while loading { try? await Task.sleep(nanoseconds: 100_000_000) }
            return models
        }
        loading = true
        defer { loading = false }
        do {
            models = try await MistralClient.shared.models()
            fetchedAt = Date()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            // Keep an earlier list: a dropped connection should not hide the models a session is using.
        }
        return models
    }

    func model(named name: String) -> MistralModel? {
        let id = MistralClient.modelID(name)
        return models.first { $0.id == id } ?? models.first { $0.aliases.contains(id) }
    }

    /// Checks a key (the one typed, or the stored one) against the models endpoint. Returns a sentence for Settings.
    func check(key: String?) async -> (ok: Bool, text: String) {
        guard !AppSettings.shared.v.offline else { return (false, MistralClient.offlineRefusal) }
        do {
            let list = try await MistralClient.shared.models(key: key)
            // Only the stored key's list replaces the cache (a key typed for a check is not saved).
            if key == nil {
                models = list
                fetchedAt = Date()
                lastError = nil
            }
            let tools = list.filter(\.tools).count
            return (true, "The key works: \(list.count) chat model\(list.count == 1 ? "" : "s") (\(tools) with tools).")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    func save(key: String) async -> String? {
        if let error = MistralKey.save(key) { return error }
        hasKey = true
        fetchedAt = nil
        await ModelStore.shared.refresh()
        return nil
    }

    func removeKey() async -> String? {
        let error = MistralKey.remove()
        hasKey = MistralKey.isSet
        models = []
        fetchedAt = nil
        lastError = nil
        await ModelStore.shared.refresh()
        return error
    }
}

extension ModelStore {
    /// Models offered in pickers: Mistral's only while offline mode is off.
    var offered: [OllamaModel] {
        AppSettings.shared.v.offline ? installed.filter { !MistralClient.isMistral($0.name) } : installed
    }

    /// The Mistral entries for the installed list (no size: nothing is on this Mac).
    func mistralEntries() async -> [OllamaModel] {
        await MistralStore.shared.list().map {
            OllamaModel(name: MistralClient.name($0.id), size: 0, family: "Mistral", parameterSize: "", quantization: "cloud",
                        contextLength: $0.contextLength, modifiedAt: nil)
        }
    }

    func mistralDetails(_ name: String) -> ModelDetails {
        MistralClient.details(MistralStore.shared.model(named: name))
    }
}
