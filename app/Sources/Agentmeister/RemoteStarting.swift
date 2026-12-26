import Foundation

/// Вкладка запускается: поле `starting` для телефона. Пока агент не нарисовал поле ввода, экран пуст, и телефон
/// вместо него показывает, что происходит (remote/PROTOCOL.md).
struct TabStarting: Equatable {
    enum Kind: String { case new, resume, restart }

    /// stop: прежний процесс еще выходит. launch: запущен agentmeister, он проверяет маршрут и открывает агента.
    /// agent: процесс агента уже идет, поля ввода еще нет (виден только у Claude Code, по его реестру).
    enum Step: String { case stop, launch, agent }

    var kind: Kind
    var step: Step = .launch
    /// Начало этого шага для stop, запуска процесса для остальных.
    var at: Date

    /// Дольше этого о запуске не говорим: агент мог показать то, чего мы не узнаем, и телефону пора показать экран.
    static let limit: TimeInterval = 90

    var json: [String: Any] { ["kind": kind.rawValue, "step": step.rawValue, "at": Int(at.timeIntervalSince1970)] }

    /// Агент готов: поле ввода на экране, или он уже спрашивает. У Antigravity поля мы не знаем, ему хватает любого вывода.
    static func ready(_ lines: [String], agent: String, status: String?) -> Bool {
        if status == "waiting" || status == "busy" { return true }
        switch agent {
        // без записи в реестре поле ввода на экране осталось от прежнего процесса
        case "claude": return status != nil && RemoteInput.composerStart(lines, agent: agent) < lines.count
        case "codex", "ori": return RemoteInput.composerStart(lines, agent: agent) < lines.count
        default: return lines.contains { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
    }
}

extension TerminalTab {
    /// Что телефону сказать о запуске, nil: вкладка работает, стоит или запуск уже не показываем.
    func remoteStarting(now: Date = Date()) -> TabStarting? {
        guard !spec.terminal, spec.utility == nil else { return nil }
        if let stopping { return stopping }
        guard running, let boot else { return nil }
        let agent = RouteTarget(spec.agent).rawValue
        let lines = view.terminalContentSnapshot(region: .viewport).map { RemoteInput.screen($0.rows).lines } ?? []
        if now.timeIntervalSince(boot.at) > TabStarting.limit || TabStarting.ready(lines, agent: agent, status: status) {
            self.boot = nil
            return nil
        }
        var shown = boot
        if spec.agent == .claude, status != nil { shown.step = .agent }
        return shown
    }
}
