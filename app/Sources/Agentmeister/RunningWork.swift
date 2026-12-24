import Foundation

/// Что остановится вместе с вкладкой: ответ агента, его фоновые агенты, workflow и команды, расписания, по которым он
/// проснулся бы сам, задания терминала. Вопрос перед закрытием вкладки и перед выходом называет это по именам.
struct RunningWork: Equatable {
    /// Идущий workflow: имя и сколько агентов в нем работает.
    struct Flow: Equatable {
        var id: String
        var name: String
        var agents: Int
    }

    /// Агент может быть посреди ответа (AppDelegate.isBusy).
    var answering = false
    var agents: [String] = []
    var flows: [Flow] = []
    /// Фоновые команды агента или то, что запущено в терминале.
    var commands: [String] = []
    /// Остальное, чего сессия ждет в фоне: наблюдения, задачи MCP.
    var tasks: [SessionSignals.Waits.Task] = []
    /// Когда сессия проснется сама.
    var wakeups: [SessionSignals.Waits.Wakeup] = []

    var isEmpty: Bool {
        !answering && agents.isEmpty && flows.isEmpty && commands.isEmpty && tasks.isEmpty && wakeups.isEmpty
    }

    @MainActor
    init(_ tab: TerminalTab) {
        guard tab.running else { return }
        if tab.spec.terminal {
            commands = Self.jobs(under: tab.shellPid, shell: (LaunchSpec.loginShell as NSString).lastPathComponent)
        } else {
            answering = AppDelegate.isBusy(tab)
            agents = tab.agents.filter { !$0.finished }.map(\.description)
            flows = tab.flows.filter { $0.state == .running }.map { Flow(id: $0.id, name: $0.name, agents: $0.working) }
            commands = tab.shells.filter { $0.status == nil }.map { $0.description.isEmpty ? $0.command : $0.description }
            tasks = (tab.waits?.tasks ?? []).filter { !$0.elsewhere }
            wakeups = tab.waits?.wakeups ?? []
        }
    }

    init(answering: Bool = false, agents: [String] = [], flows: [Flow] = [], commands: [String] = [],
         tasks: [SessionSignals.Waits.Task] = [], wakeups: [SessionSignals.Waits.Wakeup] = []) {
        self.answering = answering
        self.agents = agents
        self.flows = flows
        self.commands = commands
        self.tasks = tasks
        self.wakeups = wakeups
    }

    /// Работа нескольких вкладок вместе.
    init(all works: [RunningWork]) {
        self.init(answering: works.contains(where: \.answering), agents: works.flatMap(\.agents), flows: works.flatMap(\.flows),
                  commands: works.flatMap(\.commands), tasks: works.flatMap(\.tasks), wakeups: works.flatMap(\.wakeups))
    }

    /// Предложения для вопроса, например «Агент посреди ответа. Команды: npm run dev.»
    func text(_ l: L) -> String {
        var out: [String] = []
        if answering { out.append(l.t("Агент может быть посреди ответа.", "The agent may be mid-answer.")) }
        if !agents.isEmpty { out.append(l.t("Фоновые агенты: ", "Background agents: ") + Self.list(agents, l) + ".") }
        if !flows.isEmpty {
            out.append((flows.count == 1 ? l.t("Остановится workflow: ", "This workflow stops: ") : l.t("Остановятся workflow: ", "These workflows stop: "))
                + Self.names(flows, l) + ".")
        }
        if !commands.isEmpty { out.append(l.t("Запущено: ", "Running: ") + Self.list(commands, l) + ".") }
        if !tasks.isEmpty { out.append(l.t("Ждет в фоне: ", "Waiting in the background: ") + Self.list(tasks.map { $0.title(l) }, l) + ".") }
        if !wakeups.isEmpty { out.append(l.t("По расписанию: ", "Scheduled: ") + Self.list(wakeups.map { $0.phrase(l) }, l) + ".") }
        return out.joined(separator: " ")
    }

    /// Спросить, называя, что остановится. Пока вопрос на экране, все идет дальше: агента могли попросить с телефона.
    /// Согласились не на это, если к ответу появилось то, чего вопрос не называл, поэтому он задается еще раз. Только раз:
    /// в терминале с циклом команда каждую секунду другая, и вкладку было бы не закрыть.
    static func agreed(to work: RunningWork, now: () -> RunningWork, ask: (RunningWork) -> Bool) -> Bool {
        guard ask(work) else { return false }
        let next = now()
        let named = (work.answering || !next.answering) && Set(next.agents).isSubset(of: work.agents)
            && Set(next.flows.map(\.id)).isSubset(of: work.flows.map(\.id))
            && Set(next.commands).isSubset(of: work.commands) && Set(next.tasks.map(\.name)).isSubset(of: work.tasks.map(\.name))
            // время повторяющегося расписания сдвигается, пока вопрос на экране: сверяем только, что это оно
            && Set(next.wakeups.map(\.name)).isSubset(of: work.wakeups.map(\.name))
        return named || ask(next)
    }

    /// Что Claude Code делает с расписаниями, когда сессию открывают снова.
    static func schedulesAfterRestart(_ l: L) -> String {
        l.t("Повторяющиеся расписания Claude Code обычно возвращает вместе с сессией, разовые могут пропасть.",
            "Claude Code usually brings recurring schedules back with the session, one-time ones may be lost.")
    }

    static func list(_ names: [String], _ l: L, limit: Int = 3) -> String {
        let shown = names.prefix(limit).map(Self.short).joined(separator: ", ")
        let more = names.count - min(limit, names.count)
        return more > 0 ? shown + l.t(" и еще \(more)", " and \(more) more") : shown
    }

    /// fix-review-wave-2 (работают 4 агента), features-wave-3 (работают 3 агента)
    static func names(_ flows: [Flow], _ l: L) -> String {
        let shown = flows.prefix(3).map { flow in
            guard flow.agents > 0 else { return short(flow.name) }
            let one = flow.agents % 10 == 1 && flow.agents % 100 != 11
            return short(flow.name) + " (" + l.t(one ? "работает " : "работают ", "")
                + l.count(flow.agents, "агент", "агента", "агентов", "agent", "agents") + l.t("", " working") + ")"
        }.joined(separator: ", ")
        return flows.count > 3 ? shown + l.t(" и еще \(flows.count - 3)", " and \(flows.count - 3) more") : shown
    }

    static func short(_ text: String) -> String {
        let line = text.split(separator: "\n").first.map(String.init) ?? text
        return line.count > 48 ? String(line.prefix(47)) + "…" : line
    }

    /// Помощники приглашения оболочки живут рядом с ней всегда: это не работа, которую жалко остановить.
    private static let helpers: Set<String> = ["zsh", "bash", "sh", "fish", "dash", "starship"]

    /// Что запущено в оболочке терминала. Она лежит под лаунчером вкладки: сразу под ним или под agentmeister proxy run.
    /// Из дерева берутся верхние процессы, не считая самих оболочек: npm, а не его node.
    static func jobs(under root: pid_t, shell: String,
                     children: (pid_t) -> [pid_t] = ProcessTree.children(of:),
                     arguments: (pid_t) -> [String]? = ProcessTree.arguments(of:),
                     path: (pid_t) -> String? = ProcessTree.path(of:)) -> [String] {
        // процесс вкладки не создался, а от нулевого идет дерево всей системы: назвались бы программы из чужих окон
        guard root > 0 else { return [] }
        func name(_ args: [String]) -> String { ((args.first ?? "") as NSString).lastPathComponent }
        var queue = children(root), seen: Set<pid_t> = [root], found: pid_t?
        while !queue.isEmpty, seen.count < 1024 {
            let pid = queue.removeFirst()
            guard seen.insert(pid).inserted else { continue }
            if let args = arguments(pid), name(args) == shell { found = pid; break }
            queue += children(pid)
        }
        guard let found else { return [] }
        var out: [String] = []
        queue = children(found)
        while !queue.isEmpty, seen.count < 1024 {
            let pid = queue.removeFirst()
            // аргументов программы, запущенной от root (sudo, su, top), macOS не отдает: остается ее имя
            guard seen.insert(pid).inserted, let args = arguments(pid) ?? path(pid).map({ [$0] }) else { continue }
            let program = name(args)
            if helpers.contains(program) {
                queue += children(pid)
            } else if !program.hasPrefix("gitstatusd") {
                out.append(([(args.dropFirst().first.map { ($0 as NSString).lastPathComponent }) ?? program] + args.dropFirst(2)).joined(separator: " "))
            }
        }
        return out
    }
}
