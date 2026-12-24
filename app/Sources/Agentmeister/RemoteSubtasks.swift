import Foundation

/// Подзадачи вкладки для телефона, как ряд под полосой вкладок на Mac: параллельные задачи в своих worktree
/// (вкладки с этим родителем), workflow, фоновые агенты сессии и ее фоновые команды. Телефон показывает их строкой под
/// шапкой вкладки и списком, подробности агента и команды берет запросом `subtask`.
struct RemoteSubtasks: Equatable {
    struct Tab: Equatable {
        var id: String
        var title: String
        /// Ветка worktree из имени вкладки параллельной задачи ("agentmeister · par/drop-files").
        var branch: String?
        var running: Bool
        /// waiting, busy, idle или unknown, как у вкладки в списке.
        var status: String
    }

    struct Agent: Equatable {
        var id: String
        var text: String
        var type: String
        var done: Bool
        /// Когда переписка агента менялась последний раз, секунды с 1970.
        var at: Int
        var stopped = false
        /// Запуск workflow (Flow.id), который начал этого агента, и фаза там. text у такого агента его метка, а type имя
        /// workflow: приложения, которые о workflow не знают, показывают и то и другое.
        var flow: String?
        var phase: String?
    }

    /// Запуск workflow. done и total считают всех начатых агентов, даже если в agents вошли не все.
    struct Flow: Equatable {
        var id: String
        var name: String
        var done: Int
        var total: Int
        /// У идущего начало, у закончившегося конец, секунды с 1970.
        var at: Int
        var state: SubFlow.State
    }

    struct Shell: Equatable {
        var id: String
        var text: String
        var command: String
        /// running, ok или failed.
        var state: String
        var code: Int?
        var at: Int
        var stopped = false
    }

    var tabs: [Tab] = []
    var agents: [Agent] = []
    var flows: [Flow] = []
    var shells: [Shell] = []

    /// Сколько каждого вида уходит телефону: идущие и свежие первыми.
    static let maxItems = 30
    /// Агентов вместе с агентами workflow: их бывают сотни, а ответ на screen ограничен.
    static let maxAgents = 60
    static let maxAgentBytes = 12_000
    static let maxFlows = 20
    static let maxName = 80
    static let maxText = 160
    static let maxCommand = 400

    var isEmpty: Bool { tabs.isEmpty && agents.isEmpty && flows.isEmpty && shells.isEmpty }

    /// Примерный размер в JSON: экран под предел сообщения урезается с учетом его.
    var size: Int {
        tabs.reduce(0) { $0 + $1.title.utf8.count + ($1.branch?.utf8.count ?? 0) + 90 }
            + agents.reduce(0) { $0 + Self.size($1) }
            + flows.reduce(0) { $0 + $1.id.utf8.count + $1.name.utf8.count + 90 }
            + shells.reduce(0) { $0 + $1.text.utf8.count + $1.command.utf8.count + 90 }
    }

    private static func size(_ a: Agent) -> Int {
        a.text.utf8.count + a.type.utf8.count + 90 + (a.flow.map { $0.utf8.count + 10 } ?? 0) + (a.phase.map { $0.utf8.count + 11 } ?? 0)
    }

    var json: [String: Any] {
        var out: [String: Any] = [
            "tabs": tabs.map { t -> [String: Any] in
                var o: [String: Any] = ["id": t.id, "title": t.title, "running": t.running, "status": t.status]
                if let b = t.branch { o["branch"] = b }
                return o
            },
            "agents": agents.map { a -> [String: Any] in
                var o: [String: Any] = ["id": a.id, "text": a.text, "type": a.type, "done": a.done, "at": a.at]
                if a.stopped { o["stopped"] = true }
                if let f = a.flow { o["flow"] = f }
                if let p = a.phase { o["phase"] = p }
                return o
            },
            "shells": shells.map { s -> [String: Any] in
                var o: [String: Any] = ["id": s.id, "text": s.text, "command": s.command, "state": s.state, "at": s.at]
                if let c = s.code { o["code"] = c }
                if s.stopped { o["stopped"] = true }
                return o
            },
        ]
        if !flows.isEmpty {
            out["flows"] = flows.map { ["id": $0.id, "name": $0.name, "done": $0.done, "total": $0.total, "at": $0.at, "state": $0.state.rawValue] as [String: Any] }
        }
        return out
    }

    static func shellState(_ s: BackgroundShell) -> String { s.status == nil ? "running" : s.failed ? "failed" : "ok" }

    /// Команду остановили, а не сама упала: код 143 человеку ничего не скажет, его не шлем.
    static func stopped(_ s: BackgroundShell) -> Bool { s.status != nil && (s.status == "killed" || BackgroundShells.stoppedFromApp(s.id)) }

    /// Просьба сессии остановить ее фонового агента. Он живет внутри Claude Code, и остановить его может только TaskStop.
    static func stopRequest(_ agent: SubAgent) -> String {
        let name = agent.description.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200)
        return "Stop the background agent \(agent.id) (\(name)) with TaskStop. I cancelled it from Agentmeister, so don't restart it and don't redo its work unless I ask."
    }

    static func of(children: [(id: String, title: String, project: String, running: Bool, status: String)],
                   agents: [SubAgent], flows: [SubFlow] = [], shells: [BackgroundShell]) -> RemoteSubtasks {
        var out = RemoteSubtasks()
        out.tabs = children.prefix(maxItems).map { c in
            let parts = c.project.components(separatedBy: " · ")
            return Tab(id: c.id, title: String(c.title.prefix(maxText)), branch: parts.count > 1 ? parts.last : nil, running: c.running, status: c.status)
        }
        // идущие по началу: по последней записи они менялись бы местами с каждым опросом. Закончившиеся свежие первыми
        func place(_ f: SubFlow) -> (Int, Double, String) { f.state == .running ? (0, f.started.timeIntervalSince1970, f.id) : (1, -f.at.timeIntervalSince1970, f.id) }
        let flows = flows.sorted { place($0) < place($1) }
        out.agents = pick(agents, flows)
        out.flows = flows.prefix(maxFlows)
            .map {
                Flow(id: $0.id, name: String($0.name.prefix(maxName)), done: $0.done, total: $0.agents.count,
                     at: Int(($0.state == .running ? $0.started : $0.at).timeIntervalSince1970), state: $0.state)
            }
        out.shells = shells.sorted { ($0.status == nil ? 0 : 1, -($0.finishedAt ?? $0.started).timeIntervalSince1970) < ($1.status == nil ? 0 : 1, -($1.finishedAt ?? $1.started).timeIntervalSince1970) }
            .prefix(maxItems)
            .map { s in
                Shell(id: s.id, text: String(s.description.prefix(maxText)), command: String(s.command.prefix(maxCommand)), state: shellState(s),
                      code: stopped(s) ? nil : s.exitCode, at: Int((s.finishedAt ?? s.started).timeIntervalSince1970), stopped: stopped(s))
            }
        return out
    }

    /// Агенты для телефона. Не поместились закончившие давно. Сначала обычные: идущие, потом закончившие. За ними агенты
    /// workflow, запуск за запуском и по фазам, как в списке окна: строки не прыгают, когда агент пишет или заканчивает.
    private static func pick(_ agents: [SubAgent], _ flows: [SubFlow]) -> [Agent] {
        func fresh(_ a: SubAgent, _ b: SubAgent) -> Bool {
            (a.finished ? 1 : 0, -a.modified.timeIntervalSince1970) < (b.finished ? 1 : 0, -b.modified.timeIntervalSince1970)
        }
        let all = agents.sorted(by: fresh).prefix(maxItems) + flows.flatMap(\.byPhase)
        var kept: [String: Agent] = [:], bytes = 0
        for a in all.sorted(by: fresh).prefix(maxAgents) {
            let agent = Agent(id: a.id, text: String(a.description.prefix(maxText)), type: String(a.type.prefix(maxName)), done: a.finished,
                              at: Int(a.modified.timeIntervalSince1970), stopped: a.stopped || a.failed, flow: a.flow, phase: a.phase)
            bytes += size(agent)
            if bytes > maxAgentBytes { break }
            kept[a.id] = agent
        }
        return all.compactMap { kept.removeValue(forKey: $0.id) }
    }

    /// Подробности фонового агента: задание, итоговый отчет (или последний текст агента), число шагов и модель.
    static func agentDetail(_ agent: SubAgent, transcript t: SubAgents.Transcript) -> [String: Any] {
        let report = t.entries.last { $0.kind == .report } ?? t.entries.last { $0.kind == .text }
        var out: [String: Any] = ["kind": "agent", "id": agent.id, "text": agent.description, "type": agent.type, "done": agent.finished,
                                  "prompt": String(t.prompt.prefix(4000)), "calls": t.calls, "tokens": t.tokens]
        if agent.stopped || agent.failed { out["stopped"] = true }
        if let flow = agent.flow { out["flow"] = flow }
        if let phase = agent.phase { out["phase"] = phase }
        if let report { out["report"] = String(report.text.prefix(12000)) }
        if let model = t.model { out["model"] = model }
        if let s = t.start, let e = t.end { out["seconds"] = Int(e.timeIntervalSince(s)) }
        return out
    }

    /// Подробности фоновой команды: команда, состояние и хвост вывода (до 16 КБ).
    static func shellDetail(_ s: BackgroundShell, output: String?) -> [String: Any] {
        var out: [String: Any] = ["kind": "shell", "id": s.id, "text": s.description, "command": String(s.command.prefix(4000)), "state": shellState(s)]
        if stopped(s) { out["stopped"] = true } else if let c = s.exitCode { out["code"] = c }
        if let output { out["output"] = output }
        return out
    }

    /// Последние [limit] байт файла вывода, с целой строки.
    static func tail(_ path: String, limit: Int = 16_000) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let from = size > UInt64(limit) ? size - UInt64(limit) : 0
        try? handle.seek(toOffset: from)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        if from > 0, let nl = text.firstIndex(of: "\n") { text = "…" + text[text.index(after: nl)...] }
        return text
    }
}
