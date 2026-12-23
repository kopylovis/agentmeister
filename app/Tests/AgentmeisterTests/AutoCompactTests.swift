import Foundation
import Testing
@testable import Agentmeister

private func mark(_ size: Int, _ model: String? = "claude-opus-5-6", _ settings: [[String: Any]] = [], _ env: [String: String] = [:]) -> AutoCompact {
    .claude(size: size, model: model, settings: settings, env: env)
}

/// Числа из документации Claude Code: 1M без настроек сжимается около 367K, с окном 1M около 967K.
@Test func autocompactMarkFollowsTheDocumentedRules() {
    #expect(mark(1_000_000) == .at(367_000) && mark(1_000_000, nil) == .at(367_000))
    #expect(mark(200_000) == .at(167_000))
    // у прежних моделей с окном 1M сжатие у конца окна
    #expect(mark(1_000_000, "claude-opus-4-6[1m]") == .at(967_000) && mark(1_000_000, "claude-opus-4-7") == .at(367_000))
}

@Test func autocompactSettingsMoveTheMark() {
    #expect(mark(1_000_000, "claude-opus-5-6", [["autoCompactWindow": 1_000_000]]) == .at(967_000))
    // окно модели важнее общего, "auto" возвращает обычное, ближний файл важнее дальнего
    #expect(mark(1_000_000, "claude-opus-5-6", [["autoCompactWindow": 300_000, "modelSettings": ["claude-opus-5-6": ["autoCompactWindow": 500_000]]]]) == .at(467_000))
    #expect(mark(1_000_000, "claude-opus-5-6", [["autoCompactWindow": "auto"], ["autoCompactWindow": 500_000]]) == .at(367_000))
    // переменная важнее настроек, окно не больше окна модели
    #expect(mark(1_000_000, nil, [["autoCompactWindow": 300_000]], ["CLAUDE_CODE_AUTO_COMPACT_WINDOW": "600k"]) == .at(567_000))
    #expect(mark(200_000, nil, [["autoCompactWindow": 500_000]]) == .at(167_000))
    #expect(mark(200_000, nil, [["env": ["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "50"]]]) == .at(100_000))
}

@Test func autocompactCanBeOff() {
    #expect(mark(200_000, nil, [["autoCompactEnabled": false]]) == .off)
    #expect(mark(200_000, nil, [], ["DISABLE_AUTO_COMPACT": "1"]) == .off)
}

@Test func codexMarkComesOnlyFromItsConfig() {
    #expect(AutoCompact.codex("model = \"x\"\nmodel_auto_compact_token_limit = 200_000\n") == .at(200_000))
    #expect(AutoCompact.codex("# model_auto_compact_token_limit = 5\n") == nil)
}
