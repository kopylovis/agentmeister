import Foundation
import Testing
@testable import Agentmeister

private func row(_ check: String, _ text: String = "x", fix: [String]? = nil) -> DoctorData.Row {
    DoctorData.Row(check: check, level: "warn", text: text, fix: fix)
}

/// Команду исправления называет сам agentmeister doctor, строка без нее остается без кнопки.
@Test func doctorFixComesFromTheRow() throws {
    let json = """
    {"rows": [
      {"check": "lid", "level": "warn", "text": "сон отключен: agentmeister lid release", "fix": ["lid", "release"]},
      {"check": "iterm", "level": "bad", "text": "хуки iTerm2 вызывают cc-status, а файла нет", "fix": []},
      {"check": "settings", "level": "warn", "text": "строки состояния нет: agentmeister setup", "fix": []},
      {"check": "skills", "level": "warn", "text": "скиллы с ошибками", "fix": []}]}
    """
    let rows = try JSONDecoder().decode(DoctorData.self, from: Data(json.utf8)).rows
    #expect(rows.map(DoctorFix.init) == [.run(["lid", "release"]), nil, nil, .skills])
}

/// Файл настроек терминала меняет только команда с вопросом, и в вопросе видна сама строка.
@MainActor @Test func doctorFixAsksBeforeEditingTheShellFile() {
    let line = #"export PATH="$HOME/.local/bin:$PATH""#
    let path = row("install", "agentmeister не найдется в новом окне терминала. Добавь в ~/.zshrc строку \(line)", fix: ["setup", "--path", "--yes"])
    #expect(DoctorFix(path)?.question(path, L("ru"))?.text.contains(line) == true)
    #expect(DoctorFix.missingCommand([row("zsh", fix: ["setup", "--yes", "--steps", "zsh"]), path])?.args == ["setup", "--path", "--yes"])

    let other = row("zsh", fix: ["setup", "--yes", "--steps", "zsh"])
    #expect(DoctorFix(other)?.question(other, L("ru")) == nil)
    #expect(DoctorFix.missingCommand([other]) == nil)
}

/// "Убрать" у каждого агента зовет его же setup --remove и сначала спрашивает.
@MainActor @Test func removingFromAnAgentAsksFirst() {
    #expect(AgentRemoval.args(.claude) == ["setup", "--remove"])
    #expect(AgentRemoval.args(.codex) == ["--harness", "codex", "setup", "--remove"])
    for agent in LaunchSpec.Agent.allCases {
        let question = AgentRemoval.question(agent, L("en"))
        #expect(question.destructive && question.title.contains(agent.name))
    }
}

/// Приложение новее CLI: поля fix нет, команда берется из совета в тексте, как раньше.
@Test func doctorFixForAnOlderCLI() throws {
    let old = try JSONDecoder().decode(DoctorData.Row.self, from: Data(#"{"check": "zsh", "level": "warn", "text": "нет хука. agentmeister setup добавит"}"#.utf8))
    #expect(DoctorFix(old) == .run(["setup"]))
    #expect(DoctorFix(row("lid", "сон отключен, а сторожа нет: agentmeister lid release")) == .run(["lid", "release"]))
    #expect(DoctorFix(row("lid", "закрытая крышка усыпит Mac (agentmeister lid setup)")) == .run(["lid", "setup", "--gui"]))
    #expect(DoctorFix(row("shield")) == .run(["proxy", "shield", "on", "--gui"]))
    #expect(DoctorFix(row("codex", "Запусти agentmeister --harness codex setup")) == .run(["--harness", "codex", "setup"]))
    #expect(DoctorFix(row("codex", "Проверь этот хук в /hooks.")) == nil)
    // это setup не чинит: iTerm2 ставит свои хуки сам, а promptsill без терминала не поставился бы
    #expect(DoctorFix(row("iterm", "iTerm2 > Install Claude Code Integration, потом снова agentmeister doctor")) == nil)
    #expect(DoctorFix(row("settings", "строки состояния нет: brew install kopylovis/tap/promptsill && promptsill install")) == nil)
    #expect(DoctorFix(row("install", "agentmeister setup")) == nil)
}
