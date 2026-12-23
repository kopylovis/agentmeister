import AppKit

/// Вопрос перед тем, как перезапустить вкладку или сменить ей маршрут. Кнопки стоят в ряду с другими, и без вопроса
/// сессию перезапускал один случайный клик. Уход с proxy спрашивает отдельно и подробнее (UIState.confirmingDirect).
struct RestartQuestion: Equatable {
    enum Change: Equatable {
        case restart
        /// На proxy с прямого маршрута.
        case proxy
        /// Через другую подписку, nil: по очереди через все.
        case subscription(String?)
        case strict(Bool)
    }

    var title: String
    var text: String
    var button: String
}

extension RestartQuestion {
    @MainActor
    init(_ change: Change, tab: TerminalTab, proxy: AppState.Proxy?, work: RunningWork, l: L) {
        let spec = tab.spec
        let update = change == .restart && TerminalTab.restartUpdates && spec.agent == .claude && spec.utility == nil
        var lines: [String] = []
        switch change {
        case .restart:
            title = l.t("Перезапустить «\(tab.title)»?", "Restart “\(tab.title)”?")
            button = l.t("Перезапустить", "Restart")
        case .proxy, .subscription:
            title = l.t("Сменить маршрут «\(tab.title)»?", "Change the route of “\(tab.title)”?")
            button = l.t("Сменить и перезапустить", "Change and restart")
            var next = spec
            next.direct = false
            if case .subscription(let name) = change { next.subscription = name }
            lines.append(l.t("Сейчас \(spec.routeLabel(l, proxy: proxy)), станет \(next.routeLabel(l, proxy: proxy)).",
                             "Now \(spec.routeLabel(l, proxy: proxy)), then \(next.routeLabel(l, proxy: proxy))."))
        case .strict(let on):
            title = on ? l.t("Включить строгий режим «\(tab.title)»?", "Turn strict mode on for “\(tab.title)”?")
                       : l.t("Снять строгий режим «\(tab.title)»?", "Turn strict mode off for “\(tab.title)”?")
            button = l.t("Перезапустить", "Restart")
        }
        // с обновлением вкладка сама ждет, пока агент освободится (PendingRestart), без него он останавливается сразу
        if update {
            lines.append(l.t("Сначала обновится Claude Code. Вкладка перезапустится, когда агент освободится.",
                             "Claude Code updates first. The tab restarts once the agent is free."))
        }
        let running = update ? RunningWork(agents: work.agents, commands: work.commands) : work
        if !running.isEmpty { lines.append(running.text(l) + " " + l.t("Все это остановится.", "All of it stops.")) }
        lines.append(spec.utility != nil ? l.t("Команда запустится заново.", "The command runs again.")
                     : spec.terminal ? l.t("Терминал откроется заново в той же папке.", "The terminal opens again in the same folder.")
                     : spec.agent == .agy && tab.sessionId == nil ? l.t("Откроется новая сессия Antigravity.", "A new Antigravity session opens.")
                     : l.t("Сессия продолжится с того же места.", "The session picks up where it left off."))
        text = lines.joined(separator: "\n\n")
    }

    /// Перезапуск сразу нескольких свободных вкладок после обновления агента.
    static func several(_ titles: [String], _ l: L) -> RestartQuestion {
        RestartQuestion(title: l.t("Перезапустить вкладки: \(titles.count)?", "Restart \(titles.count) tab(s)?"),
                        text: RunningWork.list(titles, l) + "\n\n" + l.t("Сессии продолжатся с того же места.", "The sessions pick up where they left off."),
                        button: l.t("Перезапустить", "Restart"))
    }

    /// Строгий режим вкладки на другом Mac.
    static func remoteStrict(_ tab: RemoteTab, _ l: L) -> RestartQuestion {
        RestartQuestion(title: tab.strict ? l.t("Снять строгий режим «\(tab.title)»?", "Turn strict mode off for “\(tab.title)”?")
                                          : l.t("Включить строгий режим «\(tab.title)»?", "Turn strict mode on for “\(tab.title)”?"),
                        text: (tab.status == "busy" ? l.t("Агент посреди ответа и остановится. ", "The agent is mid-answer and will stop. ") : "")
                            + l.t("Сессия продолжится с того же места.", "The session picks up where it left off."),
                        button: l.t("Перезапустить", "Restart"))
    }

    /// Показать вопрос. Первой стоит отмена, как у закрытия вкладки: случайный Enter ничего не перезапустит.
    @MainActor func ask() -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: L(UserDefaults.standard.string(forKey: "lastLang") ?? "en").cancel)
        alert.addButton(withTitle: button)
        return alert.runModal() == .alertSecondButtonReturn
    }
}

extension TerminalTab {
    /// Задать вопрос. Тесты подставляют свой ответ.
    static var confirm: (RestartQuestion) -> Bool = { $0.ask() }

    private func confirmed(_ change: RestartQuestion.Change) -> Bool {
        let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
        return Self.confirm(RestartQuestion(change, tab: self, proxy: Backend.main?.state.proxy, work: RunningWork(self), l: l))
    }

    /// Перезапуск по кнопке, из меню, по ⌘R и из палитры: всегда после вопроса.
    func askRestart() {
        // вкладка уже ждет обновления, и об этом говорит баннер
        guard pendingRestart == nil, confirmed(.restart) else { return }
        restartPreferred()
    }

    func askProxy() {
        if confirmed(.proxy) { switchRoute() }
    }

    func askSubscription(_ name: String?) {
        if confirmed(.subscription(name)) { switchSubscription(name) }
    }

    func askStrict() {
        if confirmed(.strict(!spec.strict)) { switchStrict() }
    }
}
