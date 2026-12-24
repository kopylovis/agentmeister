import Foundation
import Testing
@testable import Agentmeister

@Test func scrambleEndsOnBothTexts() {
    let ru = "Посмотри на [Image #1]\nи исправь", en = "Look at [Image #1]\nand fix it"
    #expect(InputTranslationOverlay.scramble(ru, into: en, progress: 1, tick: 7) == en)
    #expect(InputTranslationOverlay.scramble(ru, into: ru, progress: 0, tick: 7, noise: 0) == ru)
    let noisy = InputTranslationOverlay.scramble(ru, into: en, progress: 0, tick: 7)
    #expect(noisy.count == ru.count)
    #expect(Array(noisy).enumerated().allSatisfy { i, c in Array(ru)[i].isLetter || c == Array(ru)[i] })
}

@Test func scrambleKeepsImageLabels() {
    let ru = "[Image #10] что написано на картинке?"
    for tick in 0..<20 {
        #expect(InputTranslationOverlay.scramble(ru, into: ru, progress: 0, tick: tick).hasPrefix("[Image #10] "))
    }
}

@Test func translateKeyProviderByShape() {
    #expect(TranslateKey.provider("sk-or-v1-0123456789abcdef0123") == "OpenRouter")
    #expect(TranslateKey.provider("  AIza" + String(repeating: "x", count: 35) + "\n") == "Google AI Studio")
    #expect(TranslateKey.provider("AQ." + String(repeating: "A", count: 40)) == "Google AI Studio")
    #expect(TranslateKey.provider("sk-ant-api03-abc") == nil)
    #expect(TranslateKey.provider("") == nil)
}

@Test func codexEditorKeyFromConfig() {
    #expect(TerminalTab.codexEditorKey("") == "\u{07}")
    #expect(TerminalTab.codexEditorKey("[tui.keymap.global]\nopen_external_editor = \"ctrl-e\"\n") == "\u{05}")
    #expect(TerminalTab.codexEditorKey("[tui.keymap.global]\nopen_external_editor = \"alt-g\"\n") == nil)
    #expect(TerminalTab.codexEditorKey("# open_external_editor = \"ctrl-e\"\nmodel = \"x\"") == "\u{07}")
}

/// Перевод из полей приложения уходил напрямую, какой бы маршрут ни был у вкладки. Теперь он тот же, что у сессии.
@Test func translationTakesTheRouteOfTheSession() throws {
    var spec = LaunchSpec(projectName: "p", projectPath: "/tmp")
    #expect(spec.routeKey == "vps")
    spec.subscription = "home"
    #expect(spec.routeKey == "vps:home")
    spec.direct = true
    #expect(spec.routeKey == "direct")
    var state = AppState()
    #expect(state.routeKey(.claude, proxyOnDisk: true) == "vps" && state.routeKey(.claude, proxyOnDisk: false) == "direct")
    func proxy(_ json: String) throws { state.proxy = try JSONDecoder().decode(AppState.Proxy.self, from: Data(json.utf8)) }
    let subs = #""subscriptions": [{"name": "main"}, {"name": "home"}]"#
    try proxy(#"{"configured": true, "defaultRoute": "ask", \#(subs)}"#)
    #expect(state.routeKey(.claude) == "vps")
    try proxy(#"{"configured": true, "defaultRoute": "direct", "routes": {"claude": "vps:home"}, \#(subs)}"#)
    #expect(state.routeKey(.claude) == "vps:home" && state.routeKey(.codex) == "direct")
    try proxy(#"{"configured": false}"#)
    #expect(state.routeKey(.claude) == "direct")
}
