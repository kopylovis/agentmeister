import Foundation

/// Вопросы перед тем, как перезапустить вкладку или сменить ей маршрут. Кнопки стоят в ряду с другими, и без вопроса
/// сессию перезапускал один случайный клик.
enum RestartChange: Equatable {
    case restart
    /// На proxy с прямого маршрута.
    case proxy
    /// Мимо proxy.
    case direct
    /// Через другую подписку, nil: по очереди через все.
    case subscription(String?)
    case strict(Bool)
    /// Чтобы Remote Control включился или выключился сейчас: вписать команду в идущую сессию было нельзя.
    case remoteControl(Bool)
}

extension Question {
    @MainActor
    init(_ change: RestartChange, tab: TerminalTab, proxy: AppState.Proxy?, work: RunningWork, l: L) {
        let spec = tab.spec
        let update = change == .restart && TerminalTab.restartUpdates && spec.agent == .claude && spec.utility == nil
        var lines: [String] = []
        var (button, destructive, cancel) = (l.t("Перезапустить", "Restart"), false, String?.none)
        let title: String
        switch change {
        case .restart:
            title = l.t("Перезапустить «\(tab.title)»?", "Restart “\(tab.title)”?")
        case .proxy, .subscription:
            title = l.t("Сменить маршрут «\(tab.title)»?", "Change the route of “\(tab.title)”?")
            button = l.t("Сменить", "Change")
            var next = spec
            next.direct = false
            if case .subscription(let name) = change { next.subscription = name }
            lines.append(l.t("Сейчас \(spec.routeLabel(l, proxy: proxy)), станет \(next.routeLabel(l, proxy: proxy)).",
                             "Now \(spec.routeLabel(l, proxy: proxy)), then \(next.routeLabel(l, proxy: proxy))."))
        case .direct:
            title = l.t("Перезапустить «\(tab.title)» без proxy?", "Restart “\(tab.title)” without the proxy?")
            button = l.t("Без proxy", "No proxy")
            destructive = true
            lines.append(l.t("Сервисы увидят настоящий IP и страну, и аккаунт могут проверить или заблокировать. Агент выйдет из песочницы: сеть напрямую, список host-run и настройки proxy открыты для правки.",
                             "Services will see your real IP and country, and the account may be checked or blocked. The agent leaves the sandbox: direct network, and it can edit the host-run list and the proxy settings."))
        case .strict(let on):
            title = on ? l.t("Включить строгий режим «\(tab.title)»?", "Turn strict mode on for “\(tab.title)”?")
                       : l.t("Снять строгий режим «\(tab.title)»?", "Turn strict mode off for “\(tab.title)”?")
        case .remoteControl(let on):
            title = on ? l.t("Подключить Remote Control сейчас?", "Connect Remote Control now?")
                       : l.t("Отключить Remote Control сейчас?", "Disconnect Remote Control now?")
            cancel = l.t("Позже", "Later")
            lines.append(l.t("Claude Code занят вопросом или в строке ввода есть текст, поэтому сейчас поможет только перезапуск. Иначе это сработает при следующем запуске.",
                             "Claude Code is showing a question or the prompt has text, so only a restart applies it now. Otherwise it applies on the next start."))
        }
        // с обновлением вкладка сама ждет, пока агент освободится (PendingRestart), без него он останавливается сразу
        if update {
            lines.append(l.t("Сначала обновится Claude Code, вкладка перезапустится, когда агент освободится.",
                             "Claude Code updates first, and the tab restarts once the agent is free."))
        }
        let running = update ? RunningWork(agents: work.agents, commands: work.commands) : work
        if !running.isEmpty { lines.append(running.text(l) + " " + l.t("Все это остановится.", "All of it stops.")) }
        lines.append(spec.utility != nil ? l.t("Команда запустится заново.", "The command runs again.")
                     : spec.terminal ? l.t("Терминал откроется заново в той же папке.", "The terminal opens again in the same folder.")
                     : spec.agent == .agy && tab.sessionId == nil ? l.t("Откроется новая сессия Antigravity.", "A new Antigravity session opens.")
                     : l.t("Сессия продолжится с того же места.", "The session picks up where it left off."))
        self.init(title: title, text: lines.joined(separator: " "), button: button, destructive: destructive, cancel: cancel)
    }

    /// Перезапуск сразу нескольких свободных вкладок после обновления агента.
    static func several(_ titles: [String], _ l: L) -> Question {
        Question(title: l.t("Перезапустить вкладки: \(titles.count)?", "Restart \(titles.count) tab(s)?"),
                        text: RunningWork.list(titles, l) + ". " + l.t("Сессии продолжатся с того же места.", "The sessions pick up where they left off."),
                        button: l.t("Перезапустить", "Restart"))
    }

    /// Строгий режим вкладки на другом Mac.
    static func remoteStrict(_ tab: RemoteTab, _ l: L) -> Question {
        Question(title: tab.strict ? l.t("Снять строгий режим «\(tab.title)»?", "Turn strict mode off for “\(tab.title)”?")
                                          : l.t("Включить строгий режим «\(tab.title)»?", "Turn strict mode on for “\(tab.title)”?"),
                        text: (tab.status == "busy" ? l.t("Агент посреди ответа и остановится. ", "The agent is mid-answer and will stop. ") : "")
                            + l.t("Сессия продолжится с того же места.", "The session picks up where it left off."),
                        button: l.t("Перезапустить", "Restart"))
    }
}

extension TerminalTab {
    /// Задать вопрос. Тесты подставляют свой ответ.
    static var confirm: (Question) -> Bool = { $0.ask() }

    private func confirmed(_ change: RestartChange) -> Bool {
        let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
        return Self.confirm(Question(change, tab: self, proxy: Backend.main?.state.proxy, work: RunningWork(self), l: l))
    }

    /// Перезапуск по кнопке, из меню, по ⌘R и из палитры: всегда после вопроса.
    func askRestart() {
        // вкладка уже ждет обновления, и об этом говорит баннер
        guard pendingRestart == nil, confirmed(.restart) else { return }
        restartPreferred()
    }

    func askProxy() {
        if confirmed(.proxy) { switchRoute(direct: false) }
    }

    /// Мимо proxy.
    func askDirect() {
        if confirmed(.direct) { switchRoute(direct: true) }
    }

    /// Перезапустить, чтобы Remote Control переключился сейчас. Отказ: переключится при следующем запуске.
    func askRemoteControl() {
        if confirmed(.remoteControl(spec.remoteControl)) { restart() }
    }

    func askSubscription(_ name: String?) {
        if confirmed(.subscription(name)) { switchSubscription(name) }
    }

    func askStrict() {
        let on = !spec.strict
        if confirmed(.strict(on)) { switchStrict(to: on) }
    }
}
