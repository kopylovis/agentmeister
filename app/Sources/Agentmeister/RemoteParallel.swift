import Foundation

// Параллельные задачи того Mac: начать, открыть вкладку в их worktree и завершить через PR, слиянием или выбросом.

/// Завершение параллельной задачи через agentmeister parallel. Одна команда и для экрана проекта, и для другого Mac:
/// начатое отсюда видно там.
enum ParallelFinish {
    static let actions = ["pr", "merge", "drop"]

    /// force: выбросить вместе с незакоммиченным и невлитым.
    static func args(_ action: String, branch: String, path: String, force: Bool = false) -> [String] {
        ["parallel", action, branch, "-p", path] + (force ? ["--force"] : [])
    }

    static func title(_ action: String, _ l: L) -> String {
        switch action {
        case "pr": l.t("Через PR, дождаться CI и слить", "Through a PR, wait for CI and merge")
        case "merge": l.t("Вливаю локально", "Merging locally")
        case "drop": l.t("Выбрасываю", "Dropping")
        default: action
        }
    }

    static func matches(_ args: [String], path: String, branch: String? = nil) -> Bool {
        args.count >= 5 && args[0] == "parallel" && actions.contains(args[1]) && args[4] == path && (branch == nil || args[2] == branch)
    }

    /// Имя ветки уходит аргументом команды: похожее на ключ поменяло бы ее смысл.
    static func valid(_ branch: String) -> Bool {
        !branch.isEmpty && branch.count <= 250 && !branch.hasPrefix("-") && !branch.unicodeScalars.contains { $0.value <= 0x20 }
    }
}

/// Как идет завершение задачи.
struct RemoteParallelRun: Equatable {
    var branch: String
    var action: String
    /// running, done или failed.
    var phase: String
    /// Последняя строка, пока идет, а у неудачи конец вывода: что помешало.
    var text: String

    var json: [String: Any] { ["branch": branch, "action": action, "phase": phase, "text": text] }
}

/// Вкладка открылась, или agentmeister на том Mac объяснил, почему нет.
enum RemoteOpened: Equatable {
    case tab(String)
    case reason(String)

    var json: [String: Any] {
        switch self {
        case .tab(let id): ["t": "opened", "tab": id]
        case .reason(let text): ["t": "opened", "reason": String(text.prefix(2000))]
        }
    }
}

struct RemoteParallelTask: Equatable {
    var project: String
    var text: String
    var via: String?
    /// Вкладка, от которой начата задача: встанет ее подзадачей.
    var from: String?
    /// С копией разговора этой вкладки.
    var fork = false
}

extension Workspace {
    func remoteParallelNew(_ task: RemoteParallelTask) async -> Result<RemoteOpened, RemoteRefusal> {
        guard let state = Backend.main?.state,
              let p = state.projects.first(where: { RemoteProject.id($0.path) == task.project }) else { return .failure(.noProject) }
        guard let text = RemoteInput.clean(task.text) else { return .failure(.badText) }
        let subscription: String?
        switch remoteSubscription(state, target: RouteTarget(.claude), route: task.via.map(RemoteRoute.proxy) ?? .standard) {
        case .failure(let r): return .failure(r)
        case .success(let s): subscription = s
        }
        // вкладка другого проекта родителем не станет
        let parent = task.from.flatMap { visibleTab($0) }.map { root(of: $0) }.flatMap { t in
            t.spec.utility == nil && state.project(containing: t.spec.projectPath)?.path == p.path && visibleTab(t.id.uuidString) != nil ? t : nil
        }
        var sid: String?
        if task.fork {
            guard let parent, parent.spec.agent == .claude, let id = parent.sessionId else { return .failure(.gone) }
            sid = id
        }
        let spec = LaunchSpec(projectName: p.name, projectPath: p.path, agent: .claude, direct: false, subscription: subscription)
        switch await prepareParallel(spec, project: p, task: text, forkSid: sid, l: L(state.lang)) {
        case .failure(let e): return .success(.reason(e.text))
        case .success(var parallel):
            parallel.parent = parent?.id
            open(parallel, select: false)
            guard let tab = tabs.last(where: { $0.spec.projectPath == parallel.projectPath }) else { return .failure(.failed) }
            return .success(.tab(tab.id.uuidString))
        }
    }

    /// Вкладка в worktree задачи. Уже открытая отвечает собой: второй агент на той же ветке не нужен.
    func remoteParallelOpen(project: String, branch: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) async -> Result<RemoteOpened, RemoteRefusal> {
        guard let p = Backend.main?.state.projects.first(where: { RemoteProject.id($0.path) == project }) else { return .failure(.noProject) }
        guard let data: ProjectData = await Backend.json(["app-state", "project", p.path]) else { return .failure(.failed) }
        guard let task = data.parallel?.first(where: { $0.branch == branch }) else { return .failure(.gone) }
        if let tab = tabs.first(where: { $0.spec.projectPath == task.path && $0.spec.utility == nil && !$0.spec.terminal && $0.open }) {
            return visibleTab(tab.id.uuidString) == nil || tab.asleep && !tab.wake() ? .failure(.live) : .success(.tab(tab.id.uuidString))
        }
        if task.running { return .failure(.live) }
        return remoteStart(name: p.name + " · " + branch, path: task.path, agent: agent, prompt: prompt, route: route, model: model).map { .tab($0) }
    }

    func remoteParallelFinish(project: String, branch: String, action: String, force: Bool) -> RemoteRefusal? {
        guard let state = Backend.main?.state,
              let p = state.projects.first(where: { RemoteProject.id($0.path) == project }) else { return .noProject }
        guard ParallelFinish.actions.contains(action), ParallelFinish.valid(branch) else { return .badText }
        // agentmeister видит в worktree только Claude Code, а вкладка может быть и с другим агентом
        if tabs.contains(where: { $0.open && $0.spec.projectName == p.name + " · " + branch }) { return .running }
        // одна ветка, одно завершение: слияние во время PR сломало бы оба
        if CommandRuns.shared.latest(where: { ParallelFinish.matches($0, path: p.path, branch: branch) })?.phase == .running { return .busy }
        CommandRuns.shared.start(ParallelFinish.args(action, branch: branch, path: p.path, force: force && action == "drop"),
                                 title: ParallelFinish.title(action, L(state.lang)), icon: "arrow.triangle.merge", host: .main, sheet: false)
        return nil
    }

    func remoteParallelRuns(project: String) -> Result<[RemoteParallelRun], RemoteRefusal> {
        guard let p = Backend.main?.state.projects.first(where: { RemoteProject.id($0.path) == project }) else { return .failure(.noProject) }
        var out: [String: RemoteParallelRun] = [:]
        for run in CommandRuns.shared.runs where ParallelFinish.matches(run.args, path: p.path) {
            let phase = switch run.phase { case .running: "running"; case .done: "done"; case .failed: "failed" }
            let text = run.phase == .failed ? String(run.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(1500)) : String((run.reason ?? "").prefix(300))
            out[run.args[2]] = .init(branch: run.args[2], action: run.args[1], phase: phase, text: text)
        }
        return .success(out.values.sorted { $0.branch < $1.branch }.prefix(20).map { $0 })
    }
}
