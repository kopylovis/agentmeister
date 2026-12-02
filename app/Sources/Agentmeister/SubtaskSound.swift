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

    /// Опрос нашел новые списки агентов и команд. Звук, если что-то из того, что раньше шло, закончилось.
    static func check(oldAgents: [SubAgent], newAgents: [SubAgent], oldShells: [BackgroundShell], newShells: [BackgroundShell]) {
        if ended(oldAgents: oldAgents, newAgents: newAgents, oldShells: oldShells, newShells: newShells) { play() }
    }

    /// Закончилась ли подзадача, которую прошлый опрос застал идущей. Остановленные из приложения или убитые
    /// команды не считаются: их остановили руками.
    nonisolated static func ended(oldAgents: [SubAgent], newAgents: [SubAgent], oldShells: [BackgroundShell],
                                  newShells: [BackgroundShell], now: Date = Date()) -> Bool {
        // агент без метки окончания через 10 минут тишины тоже считается законченным, но это брошенный, а не готовый
        let agentDone = newAgents.contains { a in
            a.finished && now.timeIntervalSince(a.modified) < 10 * 60 && oldAgents.contains { $0.id == a.id && !$0.finished }
        }
        let shellDone = newShells.contains { s in
            guard let status = s.status, status != "killed", !BackgroundShells.stoppedFromApp(s.id) else { return false }
            return oldShells.contains { $0.id == s.id && $0.status == nil }
        }
        return agentDone || shellDone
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
