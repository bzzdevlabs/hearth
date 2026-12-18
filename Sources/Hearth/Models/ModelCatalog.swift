import Foundation

/// Curated models for this class of machine (Apple Silicon, 32 GB unified memory).
/// Researched 2026-12-13 from ollama.com tag pages (two passes; newest families first).
/// Too large for 32 GB as Ollama tags, so not listed: Qwen4 35B-A3B (36 GB), Flint 1.1 (24 GB), Ornith 1.5 35B (23 GB). Sizes are download sizes; a loaded model needs
/// roughly size + 2–5 GB for a 32k context.
struct CatalogModel: Identifiable, Hashable {
    enum Role: String { case main = "Main agent", coding = "Coding", small = "Small & fast", mid = "Mid-size", experimental = "Experimental" }
    var tag: String
    var name: String
    var role: Role
    var sizeGB: Double
    var params: String
    var quant: String
    var context: Int
    var tools: Bool
    var thinking: Bool
    var vision: Bool
    var note: String
    var recommended = false
    /// Hugging Face repository, for models that run on the built-in MLX server (their tag is "mlx://<folder>").
    var repo: String? = nil
    var id: String { tag }
}

enum ModelCatalog {
    /// Default model for new sessions when installed.
    static let defaultMain = "mlx://Inkling-2-Mini-oQ3e-mtp"
    /// Default model for titles and cheap subagents when installed.
    static let defaultSmall = "mlx://gemma-4-E2B-it-oQ4e-mtp"

    static let entries: [CatalogModel] = [
        // Main agent. "Measured" figures come from scripts/bench.py on an M1 Pro 32 GB (13 Dec 2026, Ollama 0.40.22,
        // 32k context, 14 tool-use tasks per run).
        CatalogModel(tag: "mlx://Inkling-2-Mini-oQ3e-mtp", name: "Inkling 2 Mini (3-bit, MLX)", role: .main, sizeGB: 13.7,
                     params: "26B MoE (5.4B active)", quant: "oQ3e 3.95 bpw + draft model", context: 1_000_000, tools: true, thinking: true, vision: true,
                     note: "The same model as the Ollama build below at 3.95 bits per weight, on the built-in MLX server. Measured here (Dec 2026): the real-life coding task passed 41 of 41 checks in 10 min at 25 tok/s; 15 GB in memory instead of 23.5, so other apps keep 21 % of memory free and a helper model fits next to it. 39 of 42 tool-use tasks over three runs (always the same miss: a system-prompt rule about the order of two calls). Needs oMLX (brew install jundot/omlx/omlx).",
                     recommended: true, repo: "mlx-community/Inkling-2-Mini-oQ3e-mtp"),
        CatalogModel(tag: "mlx://Qwen4-35B-A3B-oQ2.5h-mtp", name: "Qwen4 35B-A3B (2.5-bit, MLX)", role: .main, sizeGB: 27.9,
                     params: "35B MoE (3B active) + 20B lookup table", quant: "oQ2.5h trellis + draft head", context: 1_000_000, tools: true, thinking: true, vision: true,
                     note: "Released Dec 2026. Measured here (Dec 2026, M1 Pro 32 GB): 45 to 56 tok/s, about twice Inkling 2 Mini, in 15 GB of memory (its 13 GB lookup table stays on disk, a setting Hearth applies). 39 of 42 tool-use tasks over three runs, no malformed calls; on the five mini tasks 264 of 276 hidden checks in 38 min, where Inkling 2 Mini passed all 276 in 26 min at half the token speed: Qwen4 takes more turns, writes more, misreads fine rules, and swings widely from run to run (7 to 49 turns on the same task). Needs oMLX 0.8.6rc2 or later with its grammar extra, and your permission to run the tokenizer code it ships (Models, “Allow its code…”). Prompts are read about a third faster with the oMLX app's native kernels than with a plain Homebrew build.",
                     recommended: false, repo: "Jundot/Qwen4-35B-A3B-oQ2.5h-mtp"),
        CatalogModel(tag: "inkling-2-mini:26b-a5b-nvfp4", name: "Inkling 2 Mini", role: .main, sizeGB: 20,
                     params: "26B MoE (5.4B active)", quant: "NVFP4 (MLX)", context: 1_000_000, tools: true, thinking: true, vision: true,
                     note: "Released Nov 2026. Best measured here: 42 of 42 tool-use tasks over three runs, no malformed calls, 27 tok/s, prompt cache reused between turns, vision. Heavy: 22 GB in memory at 32k context, so close other big apps. Needs Ollama 0.40.22. Reasoning Off only hides the thinking; it still costs the same tokens.",
                     recommended: false),
        CatalogModel(tag: "nemotron-3.5-lightning:30b-a3b-nvfp4", name: "Nemotron 3.5 Lightning", role: .main, sizeGB: 19,
                     params: "30B MoE (3B active)", quant: "NVFP4 (MLX)", context: 262_144, tools: true, thinking: true, vision: false,
                     note: "Released Aug 2026. Measured here: 13 of 14 tasks (one run), 34 tok/s, 19 GB in memory. Fastest of the large models, but the prompt cache was not reused between turns, so long agent sessions re-read the whole context each step. Text only."),
        CatalogModel(tag: "muse-glimmer:30b-nvfp4", name: "Muse Glimmer 30B", role: .main, sizeGB: 17,
                     params: "30B", quant: "NVFP4 (MLX)", context: 131_072, tools: true, thinking: true, vision: true,
                     note: "Released Aug 2026. Measured here: 13 of 14 tasks (one run) but only 8 tok/s and 60 tok/s prompt reading, 17 GB in memory. Accurate, too slow on this Mac for interactive work."),
        CatalogModel(tag: "gemma4:26b-a4b-it-qat", name: "Gemma 4 26B-A4B (QAT)", role: .main, sizeGB: 16,
                     params: "26B MoE (~4B active)", quant: "QAT 4-bit", context: 262_144, tools: true, thinking: true, vision: true,
                     note: "Released Apr 2026. Measured here: 37 of 42 tasks over three runs (trips on nested arguments), 29 tok/s, about 16 GB in memory. The lighter choice when Inkling 2 Mini leaves too little memory for other apps."),
        CatalogModel(tag: "qwen3.8:27b-q4_K_M", name: "Qwen3.8 27B", role: .coding, sizeGB: 18,
                     params: "27B dense", quant: "Q4_K_M", context: 262_144, tools: true, thinking: true, vision: true,
                     note: "Released Aug 2026. Highest expected coding quality that fits, but dense: roughly 8–12 tok/s here. For hard problems when slow output is acceptable."),
        CatalogModel(tag: "mimo-v2.6:9b-q8_0", name: "MiMo V2.6 9B", role: .coding, sizeGB: 10,
                     params: "9B", quant: "Q8_0", context: 262_144, tools: true, thinking: true, vision: true,
                     note: "Released Sep 2026. Compact model distilled for code and agent workflows."),
        CatalogModel(tag: "bonsai-2:27b", name: "Bonsai 2 27B (ternary)", role: .mid, sizeGB: 8.3,
                     params: "27B", quant: "ternary (q2_0)", context: 262_144, tools: true, thinking: true, vision: true,
                     note: "Released Sep 2026. A 27B model compressed to 8 GB with ternary weights; vendor claims ~98% of the original quality. Leaves room for several sessions and a helper model."),
        CatalogModel(tag: "gemma4:12b-it-q4_K_M", name: "Gemma 4 12B", role: .mid, sizeGB: 8.0,
                     params: "12B", quant: "Q4_K_M", context: 262_144, tools: true, thinking: true, vision: true,
                     note: "Released Apr 2026. Balance when memory is tight; also a lighter vision option. Not measured here."),
        CatalogModel(tag: "nemotron-3.5-bolt:e4b-q8_0", name: "Nemotron 3.5 Bolt E4B", role: .mid, sizeGB: 9.8,
                     params: "E4B", quant: "Q8_0", context: 131_072, tools: true, thinking: true, vision: true,
                     note: "Released Oct 2026. Small multimodal agent model at 8-bit precision."),
        CatalogModel(tag: "bonsai-2:9b", name: "Bonsai 2 9B (ternary)", role: .small, sizeGB: 3.2,
                     params: "9B", quant: "ternary (q2_0)", context: 262_144, tools: true, thinking: true, vision: true,
                     note: "Released Oct 2026. Measured here: 13 of 14 tasks (one run), 23 tok/s, 3.2 GB. Same accuracy as Qwen3.5 4B but slower."),
        // Helper for session titles and web page digests. Measured on an M1 Pro 32 GB (18 Dec 2026) with Hearth's own
        // prompts on eight pages of 750 to 10,000 tokens, cold cache, JSON schema enforced.
        CatalogModel(tag: "mlx://gemma-4-E2B-it-oQ4e-mtp", name: "Gemma 4 E2B (4-bit, MLX)", role: .small, sizeGB: 3.7,
                     params: "2B effective", quant: "oQ4e + draft head", context: 131_072, tools: true, thinking: false, vision: true,
                     note: "Released Apr 2026. The helper that reads web pages and names sessions, on the built-in MLX server next to the main model (4 GB in memory). Measured here: 7 of 8 page digests right in 33 s in all (700 to 1,400 tok/s reading), titles in half a second. Qwen3.5 2B got 6 of 8 with one runaway answer, Qwen3.5 4B 6 of 8 in 117 s, Qwen3.5 0.8B 1 of 8; the main model doing it itself takes 20 to 70 s a page and cannot title (its reasoning uses up the allowance).",
                     recommended: true, repo: "Jundot/gemma-4-E2B-it-oQ4e-mtp"),
        CatalogModel(tag: "qwen3.5:4b-q4_K_M", name: "Qwen3.5 4B", role: .small, sizeGB: 3.3,
                     params: "4B", quant: "Q4_K_M", context: 262_144, tools: true, thinking: true, vision: true,
                     note: "Released Mar 2026. Measured here: 13 of 14 tasks (one run), 33 tok/s, 3.8 GB in memory. Best small model tested: quick sessions, titles and cheap subagents.",
                     recommended: true),
        CatalogModel(tag: "lfm3:1.7b-q4_K_M", name: "LFM3 1.7B", role: .small, sizeGB: 1.1,
                     params: "1.7B", quant: "Q4_K_M", context: 262_144, tools: true, thinking: true, vision: false,
                     note: "Released Oct 2026. Tiny and very fast; fine for titles, not for complex reasoning. Text only."),
    ]

    /// Physical memory in GB.
    static var machineMemoryGB: Double { Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824 }

    enum Fit { case comfortable, tight, tooLarge }

    /// Rough fit estimate: weights + context overhead against ~78% of unified memory.
    /// Calibrated on an M1 Pro 32 GB: a 20 GB model loads to 22 GB and runs, with little room to spare.
    static func fit(sizeGB: Double) -> Fit {
        let budget = machineMemoryGB * 0.78
        let need = sizeGB + 3
        if need <= budget * 0.80 { return .comfortable }
        if need <= budget { return .tight }
        return .tooLarge
    }
}
