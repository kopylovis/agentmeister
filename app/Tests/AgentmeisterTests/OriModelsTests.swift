import Foundation
import Testing
@testable import Agentmeister

/// Тесты, которые читают или меняют настройки Ori в UserDefaults (модель по умолчанию, недавние, флаги запуска).
/// Swift Testing гоняет тесты параллельно, поэтому они в одной последовательной группе.
@Suite(.serialized) struct OriDefaults {}

/// Настройки Ori на время теста пустые, потом прежние.
func withOriDefaults(_ body: () -> Void) {
    let keys = [OriModels.defaultKey, OriModels.recentKey, AgentPrefs.flagsKey(.ori)]
    let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
    keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
    defer { for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) } }
    body()
}

private func model(_ id: String, _ input: Double?, _ output: Double?, free: Bool = false) -> OriModels.Model {
    OriModels.Model(id: id, name: id, input: input, output: output, context: 1_000_000, free: free)
}

@Test func turnCostAndTiers() {
    let lite = model("google/gemini-2.5-flash-lite", 0.10, 0.40)
    #expect(abs((OriModels.turnCost(lite) ?? 0) - 0.0015) < 0.00001)
    #expect(OriModels.tier(lite) == .cheap)
    #expect(OriModels.tier(model("anthropic/claude-sonnet-5.5", 2, 10)) == .medium)
    #expect(OriModels.tier(model("openai/gpt-6-astra", 10, 50)) == .expensive)
    #expect(OriModels.tier(model("nvidia/nemotron-3-ultra-550b-a55b:free", 0, 0, free: true)) == .free)
    #expect(OriModels.tier(model("openrouter/auto", nil, nil)) == .unknown)
    #expect(OriModels.costText(lite, L("en")) == "≈ $0.0015 a turn")
}

@Test func searchMatchesEveryWord() {
    let m = model("qwen/qwen3-coder", 0.3, 1)
    #expect(OriModels.matches(m, "qwen coder"))
    #expect(!OriModels.matches(m, "qwen claude"))
    #expect(OriModels.flagModel(["--theme", "ayu", "--model", "x/y"]) == "x/y")
    #expect(OriModels.flagModel(["--model=x/z"]) == "x/z")
}

extension OriDefaults {
@Test func newOriTabGetsTheChosenOrDefaultModel() {
    withOriDefaults {
        var spec = LaunchSpec(projectName: "app", projectPath: "/tmp/app", agent: .ori, direct: true)
        spec.oriSession = "ses_am0123456789abcdef0123"
        #expect(spec.needsOriModel)
        #expect(!spec.arguments.contains("--model"))
        OriModels.remember("nvidia/nemotron-3-ultra-550b-a55b:free")
        #expect(!spec.needsOriModel)
        #expect(spec.arguments.suffix(4) == ["--model", "nvidia/nemotron-3-ultra-550b-a55b:free", "--session", "ses_am0123456789abcdef0123"])
        spec.oriModel = "google/gemini-3.8-flash"
        #expect(spec.arguments.contains("google/gemini-3.8-flash"))
        // продолжение идет без --model: у сессии своя модель
        let resumed = LaunchSpec(projectName: "app", projectPath: "/tmp/app", agent: .ori, direct: true, resumeId: "ses_am1")
        #expect(!resumed.arguments.contains("--model") && !resumed.needsOriModel)
        // --model во флагах запуска сильнее выбора
        UserDefaults.standard.set("--model x/flag", forKey: AgentPrefs.flagsKey(.ori))
        #expect(spec.arguments.filter { $0 == "--model" }.count == 1 && spec.arguments.contains("x/flag"))
    }
}

@Test func recentModelsKeepFiveNewestFirst() {
    withOriDefaults {
        for id in ["a/1", "a/2", "a/3", "a/4", "a/5", "a/6", "a/2"] { OriModels.remember(id) }
        #expect(OriModels.recent == ["a/2", "a/6", "a/5", "a/4", "a/3"])
        #expect(OriModels.defaultModel == "a/2")
    }
}
}
