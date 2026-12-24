import AppKit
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
    /// Убрать из переписки скриншоты и длинные выводы. compact: потом сразу пересказать разговор.
    case slim(compact: Bool)
    /// Новая сессия в той же вкладке.
    case fresh
    /// То же, но прежняя сессия удаляется насовсем.
    case forget
    /// Остановить агента и оставить вкладку на месте, пока ее не разбудят.
    case sleep
}

extension Question {
    @MainActor
    init(_ change: RestartChange, tab: TerminalTab, proxy: AppState.Proxy?, work: RunningWork, l: L) {
        let spec = tab.spec
        let update = tab.waitsForAgent(change)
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
        case .slim(let compact):
            title = l.t("Сжать переписку «\(tab.title)»?", "Slim the transcript of “\(tab.title)”?")
            button = l.t("Сжать", "Slim")
            lines.append(l.t("Старые скриншоты и длинные выводы уйдут из файла сессии, для этого она перезапустится.",
                             "Old screenshots and long outputs are removed from the session file, and the session restarts for that."))
            if compact { lines.append(l.t("Потом Claude сразу перескажет разговор (/compact).", "Then Claude summarizes the conversation right away (/compact).")) }
        case .fresh:
            title = l.t("Начать «\(tab.title)» с чистого листа?", "Start “\(tab.title)” fresh?")
            button = l.t("Начать", "Start")
        case .forget:
            title = l.t("Забыть «\(tab.title)»?", "Forget “\(tab.title)”?")
            button = l.forget
            destructive = true
            lines.append(l.t("Проект \(spec.projectName). Переписка, история правок и строки в history.jsonl удалятся, вернуть их нельзя.",
                             "Project \(spec.projectName). The transcript, its file history and its lines in history.jsonl are deleted and can't be brought back."))
        case .sleep:
            title = l.t("Усыпить «\(tab.title)»?", "Put “\(tab.title)” to sleep?")
            button = l.t("Усыпить", "Put to sleep")
        }
        // с обновлением вкладка сама ждет, пока агент освободится (PendingRestart), без него он останавливается сразу
        if update {
            let flows = RunningWork(tab).flows
            lines.append(flows.isEmpty
                ? l.t("Сначала обновится Claude Code, вкладка перезапустится, когда агент освободится.",
                      "Claude Code updates first, and the tab restarts once the agent is free.")
                : l.t("Сначала обновится Claude Code, вкладка перезапустится, когда агент освободится и \(flows.count > 1 ? "закончатся" : "закончится") workflow: \(RunningWork.names(flows, l)).",
                      "Claude Code updates first, and the tab restarts once the agent is free and \(flows.count > 1 ? "these workflows are" : "this workflow is") done: \(RunningWork.names(flows, l))."))
        }
        if !work.isEmpty { lines.append(work.text(l) + " " + l.t("Все это остановится.", "All of it stops.")) }
        if !work.wakeups.isEmpty, change != .fresh, change != .forget { lines.append(RunningWork.schedulesAfterRestart(l)) }
        lines.append(change == .sleep
                     ? l.t("Агент остановится и освободит память, вкладка останется на месте с последним экраном. Enter или щелчок по терминалу продолжит сессию с тем же маршрутом. Первый запрос после долгого сна заново читает контекст и тратит больше лимита.",
                           "The agent stops and frees its memory, and the tab stays in place with its last screen. Enter or a click in the terminal resumes the session with the same route. After a long sleep the first request reads the context again and uses more of the limit.")
                     : spec.runsCommand ? l.t("Команда запустится заново.", "The command runs again.")
                     : spec.terminal ? l.t("Терминал откроется заново в той же папке.", "The terminal opens again in the same folder.")
                     : spec.agent == .agy && tab.sessionId == nil ? l.t("Откроется новая сессия Antigravity.", "A new Antigravity session opens.")
                     : change == .forget ? l.t("Во вкладке откроется чистая сессия.", "A clean session opens in the tab.")
                     : change == .fresh ? l.t("Контекст будет пустым, а эта сессия останется в списке.", "The context is empty, and this session stays in the list.")
                     : l.t("Сессия продолжится с того же места.", "The session picks up where it left off."))
        self.init(title: title, text: lines.joined(separator: " "), button: button, destructive: destructive, cancel: cancel)
    }

    /// Перезапуск сразу нескольких свободных вкладок после обновления агента.
    @MainActor static func several(_ tabs: [(title: String, work: RunningWork)], _ l: L) -> Question {
        let work = tabs.filter { !$0.work.isEmpty }
        return Question(title: l.t("Перезапустить вкладки: \(tabs.count)?", "Restart \(tabs.count) tab(s)?"),
                        text: RunningWork.list(tabs.map(\.title), l) + ".\n\n"
                            + (work.isEmpty ? "" : l.t("Остановится:", "This stops:") + "\n" + AppDelegate.describe(work, l) + "\n\n")
                            + l.t("Сессии продолжатся с того же места. Если агент занят или в сессии идет workflow, вкладка перезапустится, когда они закончат.",
                                  "The sessions pick up where they left off. If an agent is busy or a workflow is running, that tab restarts once they are done.")
                            + (work.contains { !$0.work.wakeups.isEmpty } ? " " + RunningWork.schedulesAfterRestart(l) : ""),
                        button: l.t("Перезапустить", "Restart"))
    }

    /// Строгий режим вкладки на другом Mac.
    static func remoteStrict(_ tab: RemoteTab, _ l: L) -> Question {
        Question(title: tab.strict ? l.t("Снять строгий режим «\(tab.title)»?", "Turn strict mode off for “\(tab.title)”?")
                                          : l.t("Включить строгий режим «\(tab.title)»?", "Turn strict mode on for “\(tab.title)”?"),
                        text: (tab.status == "busy" ? l.t("Агент посреди ответа и остановится. ", "The agent is mid-answer and will stop. ") : "")
                            + tab.stops(l)
                            + l.t("Сессия продолжится с того же места.", "The session picks up where it left off."),
                        button: l.t("Перезапустить", "Restart"))
    }
}

extension TerminalTab {
    /// Задать вопрос. Тесты подставляют свой ответ.
    static var confirm: (Question) -> Bool = { $0.ask() }

    /// Перезапуск с обновлением останавливает не посреди ответа, а когда агент освободится и закончатся workflow (PendingRestart).
    func waitsForAgent(_ change: RestartChange) -> Bool {
        change == .restart && Self.restartUpdates && spec.agent == .claude && spec.utility == nil
    }

    private func stops(by change: RestartChange) -> RunningWork {
        var work = RunningWork(self)
        if waitsForAgent(change) { (work.answering, work.flows) = (false, []) }
        return work
    }

    /// Спросить и, если согласились, сделать. Отсюда идут все вопросы о вкладке: из кнопок, меню, палитры и баннеров.
    private func ask(_ change: RestartChange, then act: @escaping @MainActor () -> Void) {
        Question.later {
            // вкладку закрыли, или она уже ждет обновления, и об этом говорит баннер
            guard !self.closed, change != .restart || self.pendingRestart == nil else { return }
            let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
            let agreed = RunningWork.agreed(to: self.stops(by: change), now: { self.stops(by: change) }) {
                Self.confirm(Question(change, tab: self, proxy: Backend.main?.state.proxy, work: $0, l: l))
            }
            if agreed, !self.closed { act() }
        }
    }

    /// Перезапуск по кнопке, из меню, по ⌘R и из палитры: всегда после вопроса.
    func askRestart() { ask(.restart) { self.restartPreferred() } }

    /// Перезапустить вкладки, где агент был свободен. Список собран, когда рисовался лист, и с тех пор кто-то из них мог
    /// начать работать: такая вкладка ждет, пока агент освободится, поэтому об ответе и о workflow вопрос не говорит.
    static func askRestart(_ tabs: [TerminalTab]) {
        Question.later {
            let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
            let stops: @MainActor () -> [(title: String, work: RunningWork)] = {
                tabs.filter { !$0.closed }.map { tab in
                    var work = RunningWork(tab)
                    // их конца вкладка дождется
                    (work.answering, work.flows) = (false, [])
                    return (tab.title, work)
                }
            }
            let total: @MainActor () -> RunningWork = { RunningWork(all: stops().map(\.work)) }
            guard !stops().isEmpty, RunningWork.agreed(to: total(), now: { total() }, ask: { _ in confirm(.several(stops(), l)) }) else { return }
            tabs.forEach { $0.restartOnceFree() }
        }
    }

    func askProxy() { ask(.proxy) { self.switchRoute(direct: false) } }

    /// Мимо proxy.
    func askDirect() { ask(.direct) { self.switchRoute(direct: true) } }

    /// Перезапустить, чтобы Remote Control переключился сейчас. Отказ: переключится при следующем запуске.
    func askRemoteControl() { ask(.remoteControl(spec.remoteControl)) { self.restart() } }

    func askSubscription(_ name: String?) { ask(.subscription(name)) { self.switchSubscription(name) } }

    func askStrict() {
        let on = !spec.strict
        ask(.strict(on)) { self.switchStrict(to: on) }
    }

    /// compact: после сжатия сразу пересказать разговор.
    func askSlim(compact: Bool = false) {
        let note = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en").slimming
        ask(.slim(compact: compact)) { self.slim(note: note, then: compact ? "/compact" : "") }
    }

    func askFresh() { ask(.fresh) { self.fresh() } }

    func askForget() {
        let note = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en").forgetting
        let sid = sessionId
        // пока вопрос был на экране, во вкладке начали другую сессию: о ней не спрашивали
        ask(.forget) { if self.sessionId == sid { self.forget(note: note) } }
    }

    /// Усыпить из меню или палитры. Занятая вкладка не засыпает никогда, поэтому вопрос не называет, что остановится:
    /// если пока он на экране, агента попросили с телефона, вкладка просто остается как была.
    func askSleep() {
        Question.later {
            guard self.sleepHold == nil else { return NSSound.beep() }
            let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
            guard Self.confirm(Question(.sleep, tab: self, proxy: Backend.main?.state.proxy, work: RunningWork(), l: l)) else { return }
            if self.sleepHold == nil { self.sleep() } else { NSSound.beep() }
        }
    }
}
