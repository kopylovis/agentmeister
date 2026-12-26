import AppKit

/// Звук конца фоновой подзадачи сессии: агента в фоне или команды Bash в фоне. Какой, выбирают в настройках
/// (EventSounds), по умолчанию Subtask, он выше и тише Prompt. Дочерние вкладки сюда не входят: это сессии Claude, о них и так
/// приходит обычное уведомление.
@MainActor
enum SubtaskSound {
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

    static func play() {
        // несколько подзадач закончились за один опрос или у разных вкладок подряд: один звук
        guard let path = EventSounds.path(.subtask), Date().timeIntervalSince(lastPlayed) > 1.5 else { return }
        lastPlayed = Date()
        SoundPlayer.play(path)
    }
}

/// Звук вопроса: агент ждет решения. Claude Code показал выбор (вопрос AskUserQuestion, разрешение, план), Codex
/// задал вопрос или просит одобрения. Какой звук, выбирают в настройках (EventSounds), по умолчанию Question. Звучит,
/// только если на вкладку сейчас не смотрят: другая вкладка, поверх экран проекта, окно не в фокусе или приложение в фоне.
@MainActor
enum QuestionSound {
    private static let stamps = (Workspace.appDir as NSString).appendingPathComponent("asked")
    private static var lastPlayed = Date.distantPast

    /// Агент вкладки ждет решения.
    static func asked(by tab: TerminalTab) {
        let watching = NSApp.isActive && Workspace.main?.watchedTab === tab && tab.view.window?.isKeyWindow == true
        guard !watching, let path = EventSounds.path(.ask), !AskStamp.bannerPlayed(tab.id, in: stamps) else { return }
        AskStamp.appPlayed(tab.id, in: stamps)
        // несколько вкладок спросили разом: один звук
        guard Date().timeIntervalSince(lastPlayed) > 2 else { return }
        lastPlayed = Date()
        SoundPlayer.play(path)
    }
}
