import Foundation

/// Readable names for model tags. The tag stays the identity everywhere (settings, sessions, requests, reports);
/// a name made here is only ever shown, never stored or sent.
///
/// The catalog's own names are not used: they follow a different style ("Inkling 2 Mini (3-bit, MLX)") and cover
/// only some models, so every model would be named by a different rule. One rule for all keeps names alike.
enum ModelNames {
    /// The name to show: the user's alias if there is one, else a name made from the tag.
    static func display(_ tag: String, aliases: [String: String]) -> String {
        if let alias = aliases[tag]?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty { return alias }
        return derived(tag)
    }

    /// Same, with the aliases from Settings.
    @MainActor static func display(_ tag: String) -> String {
        display(tag, aliases: AppSettings.shared.v.modelAliases)
    }

    /// "mlx://Qwen4-35B-A3B-oQ4e-mtp" -> "Qwen 4 35B A3B · 4-bit". Pure; never returns an empty string for a non-empty tag.
    static func derived(_ tag: String) -> String {
        if MistralClient.isMistral(tag) { return MistralClient.readableName(MistralClient.modelID(tag)) }
        var rest = Substring(tag)
        for scheme in ["mlx://", "openai://"] where rest.hasPrefix(scheme) { rest = rest.dropFirst(scheme.count) }
        // A publisher prefix ("org/name") says who made it, not what it is.
        if let slash = rest.lastIndex(of: "/") { rest = rest[rest.index(after: slash)...] }
        let cleaned = String(rest)

        // "-" and ":" separate words; "_" and "." stay inside a token so "q4_K_M" and "oQ2.5h" arrive whole.
        let tokens = cleaned.split(whereSeparator: { $0 == "-" || $0 == ":" }).map(String.init)
        var words: [String] = []
        var precision: String?
        var i = 0
        while i < tokens.count {
            let t = tokens[i]
            i += 1
            if technical.contains(t.lowercased()) { continue }
            if let bits = bitWidth(t) {
                // A second quantization token would only repeat the first.
                if precision == nil { precision = bits }
                continue
            }
            if t.lowercased() == "reap", i < tokens.count, isSize(tokens[i]) {
                words.append("pruned")
                continue
            }
            words.append(prettyWord(t))
        }
        guard !words.isEmpty else { return cleaned.isEmpty ? tag : cleaned }
        return words.joined(separator: " ") + (precision.map { " · " + $0 } ?? "")
    }

    /// Tokens that say how a file is packaged, not what the model is.
    private static let technical: Set<String> = ["mtp", "mlx", "it", "text", "optiq", "ngram", "gguf"]

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func isSize(_ t: String) -> Bool { matches(t, #"^[ae]?\d+(\.\d+)?b$"#) }

    private static func bitWidth(_ t: String) -> String? {
        let l = t.lowercased()
        switch l {
        case "nvfp4", "mxfp4": return "4-bit"
        case "bf16", "fp16": return "16-bit"
        default: break
        }
        // oQ3e, oQ2.5h, 4bit, 8Bit, q4_K_M, q8_0
        let patterns = [#"^oq(\d+(?:\.\d+)?)[a-z]?$"#, #"^(\d+)bit$"#, #"^q(\d+)(?:_[a-z0-9]+)*$"#]
        for p in patterns {
            guard let r = l.range(of: p, options: .regularExpression) else { continue }
            let digits = l[r].drop(while: { !$0.isNumber }).prefix(while: { $0.isNumber || $0 == "." })
            if !digits.isEmpty { return "\(digits)-bit" }
        }
        return nil
    }

    private static func prettyWord(_ t: String) -> String {
        if isSize(t) { return t.uppercased() }
        // "qwen3.5" -> "Qwen 3.5", "Gemma4" -> "Gemma 4"; a one-letter prefix stays attached ("v2.6" -> "V2.6").
        if let r = t.range(of: #"^[A-Za-z]{2,}(?=\d)"#, options: .regularExpression) {
            let name = String(t[r])
            let number = t[r.upperBound...]
            if number.allSatisfy({ $0.isNumber || $0 == "." }), !number.hasSuffix(".") {
                return capitalised(name) + " " + number
            }
        }
        return capitalised(t)
    }

    /// Lower-case words get a capital; anything with its own capitals ("LFM", "REAP") is left as written.
    private static func capitalised(_ w: String) -> String {
        // Names that are initials read wrong with one capital ("Gpt").
        if ["gpt", "glm", "lfm", "llm", "vl", "ai"].contains(w) { return w.uppercased() }
        return w == w.lowercased() ? w.prefix(1).uppercased() + w.dropFirst() : w
    }
}
