import AppKit

/// Звук конца фоновой подзадачи сессии: агента в фоне или команды Bash в фоне. Уведомление о самой сессии
/// звучит Prompt, а подзадача своим звуком, выше и тише (share/agentmeister/notify/Agentmeister-Subtask.wav,
/// его собирает tools/subtask_sound.py). Дочерние вкладки сюда не входят: это сессии Claude, о них и так
/// приходит обычное уведомление.
@MainActor
enum SubtaskSound {
    static let key = "notify.subtaskSound"

    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    private static let sound: NSSound? = LoginEnvironment.besideCLI("share/agentmeister/notify/Agentmeister-Subtask.wav")
        .flatMap { NSSound(contentsOfFile: $0, byReference: true) }
    private static var lastPlayed = Date.distantPast

    /// Закончилась ли подзадача, которую прошлый опрос застал идущей. Остановленные из приложения или убитые
    /// команды не считаются: их остановили руками. Workflow звучит один раз, когда закончился весь, а не с каждым агентом.
    nonisolated static func ended(oldAgents: [SubAgent], newAgents: [SubAgent], oldShells: [BackgroundShell],
                                  newShells: [BackgroundShell], oldFlows: [SubFlow] = [], newFlows: [SubFlow] = [], now: Date = Date()) -> Bool {
        // агент без метки окончания через 10 минут тишины тоже считается законченным, но это брошенный, а не готовый
        let agentDone = newAgents.contains { a in
            a.finished && !a.stopped && now.timeIntervalSince(a.modified) < 10 * 60 && oldAgents.contains { $0.id == a.id && !$0.finished }
        }
        let shellDone = newShells.contains { s in
            guard let status = s.status, status != "killed", !BackgroundShells.stoppedFromApp(s.id) else { return false }
            return oldShells.contains { $0.id == s.id && $0.status == nil }
        }
        let flowDone = newFlows.contains { f in
            (f.state == .done || f.state == .failed) && oldFlows.contains { $0.id == f.id && $0.state == .running }
        }
        return agentDone || shellDone || flowDone
    }

    /// force из настроек: прослушать звук, даже если он выключен.
    static func play(force: Bool = false) {
        guard force || enabled, let sound else { return }
        // несколько подзадач закончились за один опрос или у разных вкладок подряд: один звук
        guard force || Date().timeIntervalSince(lastPlayed) > 1.5 else { return }
        lastPlayed = Date()
        sound.stop()
        sound.play()
    }
}

/// Звук вопроса: агент ждет решения. Claude Code показал выбор (вопрос AskUserQuestion, разрешение, план), Codex
/// задал вопрос или просит одобрения. Интонация вопроса, две ноты вверх с подъемом в конце
/// (share/agentmeister/notify/Agentmeister-Question.wav, его собирает tools/question_sound.py). Звучит, только если
/// на вкладку сейчас не смотрят: другая вкладка, поверх экран проекта, окно не в фокусе или приложение в фоне.
@MainActor
enum QuestionSound {
    static let key = "notify.questionSound"

    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    private static let sound: NSSound? = LoginEnvironment.besideCLI("share/agentmeister/notify/Agentmeister-Question.wav")
        .flatMap { NSSound(contentsOfFile: $0, byReference: true) }
    private static var lastPlayed = Date.distantPast

    /// Агент вкладки ждет решения.
    static func asked(by tab: TerminalTab) {
        let watching = NSApp.isActive && Workspace.main?.watchedTab === tab && tab.view.window?.isKeyWindow == true
        if !watching { play() }
    }

    /// force из настроек: прослушать звук, даже если он выключен.
    static func play(force: Bool = false) {
        guard force || enabled, let sound else { return }
        // несколько вкладок спросили разом: один звук
        guard force || Date().timeIntervalSince(lastPlayed) > 2 else { return }
        lastPlayed = Date()
        sound.stop()
        sound.play()
    }
}
