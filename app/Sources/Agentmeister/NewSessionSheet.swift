import AppKit
import SwiftUI

/// Чем грозит маршрут напрямую: под формой новой сессии, пока он выбран.
struct DirectWarning: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Ink.amber)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Ink.amberDot.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.amberDot.opacity(0.35)))
    }
}

struct NewSessionSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.dismiss) private var dismiss
    let initialProject: String?
    @ObservedObject private var copies = WorkingCopies.shared
    @ObservedObject private var live = LiveSessions.shared

    enum StartMode: Hashable { case new, resume, parallel }

    @State private var projectPath = ""
    @State private var agent: LaunchSpec.Agent = .claude
    /// Вместо агента вкладка терминала: проект и маршрут те же, остальное не нужно.
    @State private var terminal = false
    @State private var direct = false
    @State private var subscription: String?
    /// Маршрут в режиме "спрашивать каждый раз": vps, vps:<имя> или direct, nil пока не выбран.
    @State private var asked: String?
    @State private var mode: StartMode = .new
    @State private var fork = false
    @State private var remoteControl = true
    /// Модель Ori Code. Сначала модель по умолчанию (последняя выбранная), пусто, если ее еще нет.
    @State private var oriModel = OriModels.defaultModel ?? ""
    @State private var prompt = ""
    @State private var images: [URL] = []
    /// Задача бэклога, с которой открыли лист.
    @State private var todo: TodoLink?
    /// Вкладка с этим запросом открылась: черновик больше не нужен.
    @State private var opened = false
    @FocusState private var promptFocused: Bool
    @State private var busy = false
    @State private var error: String?

    var l: L { L(backend.state.lang) }

    /// Сессия текущей вкладки, если это Claude в том же проекте: ее можно скопировать во второй Claude.
    private var forkSource: String? {
        guard let tab = workspace.current, tab.spec.utility == nil, tab.spec.agent == .claude,
              tab.spec.projectPath == projectPath else { return nil }
        return tab.sessionId
    }

    private var project: AppState.Project? { backend.state.projects.first { $0.path == projectPath } }
    /// Последняя сессия выбранного агента в проекте: ее продолжает "Продолжить последнюю". У Ori свой список,
    /// и сессия с другого маршрута переедет в хранилище выбранного (agentmeister --harness ori).
    private var lastSession: AppState.Session? {
        guard let project else { return nil }
        return agent == .ori ? backend.state.lastOriSession(in: project) : backend.state.sessions(in: project, agent: agent).first
    }

    var body: some View {
        let project = self.project
        let last = lastSession
        let exit = backend.state.proxy?.exit
        // продолжение открывается без запроса, а терминалу он не нужен: набранное при этом не теряется
        let asks = !terminal && mode != .resume
        // своя ветка и терминал никому не мешают, а продолжаемая сессия сама себе не сосед
        let mates = terminal || mode == .parallel ? [] : workspace.mates(at: projectPath, state: backend.state)
            .filter { mode != .resume || $0.session != last?.id }
        VStack(alignment: .leading, spacing: 14) {
            Text(l.newSession).font(.system(size: 17, weight: .semibold))
            SessionPromptBox {
                SessionPromptEditor(text: asks ? $prompt : .constant(""), placeholder: placeholder(last))
                    .focused($promptFocused)
                    .acceptsPastedImages($images, enabled: asks)
                    .disabled(!asks)
            } strip: {
                if asks { PromptImageStrip(images: $images, l: l) }
            } tools: {
                PromptAttachButton(images: $images, l: l).disabled(!asks).opacity(asks ? 1 : 0.45)
                Spacer(minLength: 8)
                TranslateFieldButton(text: asks ? $prompt : .constant(""), route: AskRoute.key(direct: direct, subscription: subscription)).opacity(asks ? 1 : 0.45)
            }
            if asks, todo?.project == projectPath { TodoLinkLine(todo: $todo, l: l) }
            SessionWhereRow {
                SessionProjectMenu(selection: $projectPath, projects: backend.state.projects.map { ($0.path, $0.name) }, l: l) {
                    ProjectIconView(path: projectPath)
                }
            } agents: { wide in
                AgentCapsule(selection: Binding(get: { terminal ? "terminal" : agent.rawValue }, set: { value in
                    terminal = value == "terminal"
                    if let picked = LaunchSpec.Agent(rawValue: value) { agent = picked }
                }), agents: backend.state.availableAgents.map(\.rawValue), terminal: true, wide: wide, l: l)
            }
            if !terminal, agent.experimental { Note(text: ExperimentalMark.note(agent, l)).padding(.horizontal, 14) }
            if asks && agent == .ori && oriFlagModel == nil {
                OriModelField(model: $oriModel, l: l, proxied: backend.state.proxy?.configured == true)
            }
            SegmentedCapsule(selection: $mode, options: [
                (.new, l.startNew, nil),
                (.resume, l.t("Продолжить последнюю", "Continue last"), nil),
                (.parallel, l.t("Параллельно", "In parallel"), nil),
            ], disabled: startsOff(last))
            .help(l.t("Параллельно: Claude Code в своей ветке и worktree", "In parallel: Claude Code in its own branch and worktree"))
            if !mates.isEmpty {
                FolderBusyNote(mates: mates, l: l, start: agent == .claude && mode == .new && project?.isHome == false ? { mode = .parallel } : nil)
            }
            if !terminal && mode == .parallel {
                Toggle(l.t("С копией открытого разговора: второй Claude знает все, что уже обсудили",
                           "With a copy of the open conversation, so the second Claude knows everything said so far"),
                       isOn: $fork)
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.text2)
                    .padding(.horizontal, 14)
                    .disabled(forkSource == nil)
                    .help(forkSource == nil ? l.t("Нужна открытая вкладка Claude в этом проекте", "Needs an open Claude tab in this project") : "")
            }
            VStack(alignment: .leading, spacing: 10) {
                if backend.state.askRoute(routeTarget) {
                    // "спрашивать каждый раз": маршрут не выбран, пока не нажмешь
                    AskRouteCapsule(route: $asked)
                } else {
                    SegmentedCapsule(selection: $direct, options: [
                        (false, l.t("Через proxy", "Via proxy") + (exit.map { " " + $0 } ?? ""), Ink.teal),
                        (true, l.directly, Ink.direct),
                    ])
                }
                // строка одной высоты, что бы в ней ни стояло: лист не прыгает, когда меняют маршрут
                if !direct, !backend.state.askRoute(routeTarget), let subs = backend.state.proxy?.choices, !subs.isEmpty {
                    HStack(spacing: 10) {
                        Text(l.t("Подписка", "Subscription")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        SubscriptionPicker(selection: $subscription, subscriptions: subs)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 35)
                } else { SessionRouteNote(direct: direct, missing: backend.state.askRoute(routeTarget) && asked == nil,
                                 agent: terminal ? nil : agent, warning: l.directWarning, l: l) }
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red)
            }
            HStack(spacing: 8) {
                if !terminal && agent == .claude {
                    Toggle(l.t("Remote Control с телефона", "Remote Control from your phone"), isOn: $remoteControl)
                        .foregroundStyle(Ink.text2)
                        .help(l.t("Включить Remote Control сразу, чтобы продолжить с телефона", "Turn Remote Control on right away, to continue from your phone"))
                }
                Spacer()
                PillButton(title: l.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Открыть вкладку  ⌘↩", "Open tab  ⌘↩"), prominent: true, busy: busy) {
                    open(project: project, last: last)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(project == nil || busy || backend.state.askRoute(routeTarget) && asked == nil || needsModel
                          || (!terminal && ((mode == .resume && last == nil)
                          || (mode == .parallel && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))))
            }
        }
        .padding(24)
        .frame(width: 620)
        .onAppear {
            // путь вкладки может быть worktree или подпапкой: берем проект, в котором он лежит
            let projects = backend.state.projects
            projectPath = initialProject.flatMap { p in backend.state.project(containing: p)?.path }
                ?? (projects.first { !$0.isHome } ?? projects.first)?.path ?? ""
            // агент по умолчанию удалили: первый из установленных, а без агентов терминал. Запуск Ori без модели
            // открывает лист сразу с Ori
            agent = ui.newSessionAgent.flatMap { backend.state.hasAgent($0) ? $0 : nil } ?? backend.state.preferredAgent
            ui.newSessionAgent = nil
            if !backend.state.hasAgent(agent) { terminal = true }
            defaultRoute()
            remoteControl = backend.state.remoteControlDefault
            promptFocused = !terminal
            let draft = ui.newSessionDraft.existing()
            prompt = draft.text
            images = draft.images
            todo = draft.todo
            if Demo.active, Demo.scene == "new-session-files" {
                prompt = l.t("Сверь экран оплаты с макетом", "Compare the checkout screen with the mockup")
                images = ["ledger-api", "atlas-web"].compactMap { Demo.dir.map { d in URL(fileURLWithPath: d + "/icons") }?.appendingPathComponent($0 + ".png") }
                direct = true
            }
            if Demo.active, Demo.scene == "new-session-resume" { mode = .resume }
            if Demo.active, Demo.scene == "new-session-parallel" { mode = .parallel }
            if Demo.active, Demo.scene == "new-session-terminal" { terminal = true }
        }
        .onDisappear { ui.newSessionDraft = opened ? SheetDraft() : draft.kept }
        // "спрашивать каждый раз": выбранный маршрут в те же direct и subscription, что открытие ниже
        .onChange(of: asked) {
            direct = AskRoute.direct(asked)
            subscription = AskRoute.subscription(asked)
        }
        // у агентов и терминала свои маршруты по умолчанию: выбор агента меняет и маршрут
        .onChange(of: routeTarget) { defaultRoute() }
        .onChange(of: agent) {
            if agent != .claude && mode == .parallel { mode = .new }
            resetResumeIfNothingToContinue()
        }
        // у продолжаемой сессии свой маршрут: берем его, когда выбрали продолжение, и отпускаем, когда передумали
        .onChange(of: mode) { old, new in if old == .resume || new == .resume { defaultRoute() } }
        .onChange(of: projectPath) {
            resetResumeIfNothingToContinue()
            if mode == .resume { defaultRoute() }
        }
    }

    private var draft: SheetDraft { SheetDraft(text: prompt, images: images, todo: todo) }

    private func placeholder(_ last: AppState.Session?) -> String {
        if terminal { return l.t("Терминал откроется в папке проекта, запрос ему не нужен", "The terminal opens in the project folder, no request needed") }
        if mode == .resume {
            let title = last.map { $0.title.isEmpty ? l.untitled : $0.title } ?? l.untitled
            return l.t("Продолжится сессия \"\(title)\"", "Resumes the session \"\(title)\"")
        }
        return mode == .parallel ? l.t("Задача для второго Claude", "A task for the second Claude")
            : l.t("Что сделать в этой сессии", "What this session should do")
    }

    private func startsOff(_ last: AppState.Session?) -> Set<StartMode> {
        if terminal { return [.new, .resume, .parallel] }
        return Set((last == nil ? [.resume] : []) + (agent == .claude ? [] : [.parallel]))
    }

    private var routeTarget: RouteTarget { terminal ? .terminal : RouteTarget(agent) }
    /// --model во флагах запуска Ori в настройках: он сильнее выбора, строки модели тогда нет.
    private var oriFlagModel: String? { OriModels.flagModel(AgentPrefs.flags(.ori)) }
    /// Новая сессия Ori без модели не открывается: иначе Ori взял бы openrouter/auto.
    private var needsModel: Bool { !terminal && agent == .ori && mode != .resume && oriFlagModel == nil && oriModel.isEmpty }

    private func defaultRoute() {
        if mode == .resume, let last = lastSession, let project {
            let spec = LaunchSpec.resume(last, project: project, state: backend.state)
            if spec.routeRemembered, backend.state.proxy?.configured == true {
                direct = spec.direct
                subscription = spec.subscription
                asked = backend.state.askRoute(routeTarget) ? AskRoute.key(direct: spec.direct, subscription: spec.subscription) : nil
                return
            }
        }
        direct = backend.state.routeDirect(routeTarget)
        subscription = direct ? nil : backend.state.defaultSubscription(routeTarget)
        asked = nil
    }

    /// У этого агента в этом проекте продолжать нечего: выбор возвращается к новой сессии.
    private func resetResumeIfNothingToContinue() {
        if mode == .resume && lastSession == nil { mode = .new }
    }

    private func open(project: AppState.Project?, last: AppState.Session?) {
        guard let project else { return }
        if terminal {
            workspace.openTerminal(name: project.name, path: project.path, direct: direct, state: backend.state,
                                   subscription: subscription)
            dismiss()
            return
        }
        var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: agent, direct: direct,
                              subscription: direct ? nil : subscription)
        spec.remoteControl = remoteControl && agent == .claude
        if mode != .resume {
            spec.images = images.map(\.path)
            spec.todo = draft.link(in: project.path)
        }
        if agent == .ori && mode != .resume && oriFlagModel == nil && !oriModel.isEmpty {
            spec.oriModel = oriModel
            OriModels.remember(oriModel)
        }
        switch mode {
        case .new:
            spec.firstPrompt = prompt
        case .resume:
            if let last {
                // в папке самой сессии: она могла начаться в подпапке проекта
                let saved = LaunchSpec.resume(last, project: project, state: backend.state)
                spec.projectPath = saved.projectPath
                spec.resumeId = last.id
                spec.strict = saved.strict
            }
        case .parallel:
            // ветку и worktree делает agentmeister parallel --prepare, а вкладку с задачей открываем сами
            busy = true
            error = nil
            let forkSid = fork ? forkSource : nil
            Task {
                error = await workspace.openParallel(spec, project: project, task: prompt, forkSid: forkSid, state: backend.state, l: l)
                busy = false
                if error == nil {
                    opened = true
                    dismiss()
                }
            }
            return
        }
        workspace.open(spec, remoteControl: mode == .resume && agent == .claude ? remoteControl : nil)
        // продолжение идет без запроса: набранное осталось неиспользованным
        opened = mode == .new
        dismiss()
    }
}

/// Лист параллельной задачи: только Claude Code, своя ветка и worktree, вкладка встает подзадачей агента
/// этого проекта. Агента здесь не выбрать: Codex подзадачей не бывает, а терминалу worktree не нужен.
struct ParallelSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.dismiss) private var dismiss
    let initialProject: String?

    @State private var projectPath = ""
    @State private var direct = false
    @State private var subscription: String?
    /// Маршрут в режиме "спрашивать каждый раз": vps, vps:<имя> или direct, nil пока не выбран.
    @State private var asked: String?
    @State private var fork = false
    @State private var task = ""
    /// Задача бэклога, с которой открыли лист.
    @State private var todo: TodoLink?
    @State private var opened = false
    @State private var busy = false
    @State private var error: String?
    @FocusState private var taskFocused: Bool

    var l: L { L(backend.state.lang) }

    private var project: AppState.Project? { backend.state.projects.first { $0.path == projectPath } }

    /// Сессия текущей вкладки, если это Claude в этом проекте: задача может начать с копией ее разговора.
    private var forkSource: String? {
        guard let tab = workspace.current.map({ workspace.root(of: $0) }), tab.spec.utility == nil, tab.spec.agent == .claude,
              backend.state.project(containing: tab.spec.projectPath)?.path == projectPath else { return nil }
        return tab.sessionId
    }

    var body: some View {
        let exit = backend.state.proxy?.exit
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l.t("Параллельная задача", "Parallel task")).font(.system(size: 17, weight: .semibold))
                Text(l.t("Claude Code в своей ветке и worktree. Вкладка встанет подзадачей агента этого проекта.",
                         "Claude Code in its own branch and worktree. The tab joins this project's agent as a subtask."))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    Text(l.project).foregroundStyle(Ink.muted).frame(width: 104, alignment: .leading)
                    Picker(l.project, selection: $projectPath) {
                        ForEach(backend.state.projects.filter { !$0.isHome }) { p in Text(p.name).tag(p.path) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if backend.state.askRoute(.claude) {
                    // "спрашивать каждый раз": маршрут не выбран, пока не нажмешь
                    GridRow {
                        Text(l.route).foregroundStyle(Ink.muted)
                        AskRouteCapsule(route: $asked)
                    }
                } else {
                    GridRow {
                        Text(l.route).foregroundStyle(Ink.muted)
                        SegmentedCapsule(selection: $direct, options: [
                            (false, l.t("Через proxy", "Via proxy") + (exit.map { " " + $0 } ?? ""), Ink.teal),
                            (true, l.directly, Ink.direct),
                        ])
                    }
                    if !direct, let subs = backend.state.proxy?.choices, !subs.isEmpty {
                        GridRow {
                            Text(l.t("Подписка", "Subscription")).foregroundStyle(Ink.muted)
                            SubscriptionPicker(selection: $subscription, subscriptions: subs)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(l.t("Задача", "Task")).foregroundStyle(Ink.muted)
                    Spacer(minLength: 8)
                    TranslateFieldButton(text: $task, route: AskRoute.key(direct: direct, subscription: subscription))
                }
                TextEditor(text: $task)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .focused($taskFocused)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(height: 96)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Ink.card))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Ink.buttonBorder))
                    .overlay(alignment: .topLeading) {
                        if task.isEmpty {
                            Text(l.t("Что сделать в своей ветке", "What to do in its own branch"))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Ink.faint)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
                if todo?.project == projectPath { TodoLinkLine(todo: $todo, l: l).padding(.horizontal, -10) }
                Toggle(l.t("С копией этого разговора, второй Claude знает все, что уже обсудили",
                           "With a copy of this conversation, so the second Claude knows everything said so far"),
                       isOn: $fork)
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
                    .disabled(forkSource == nil)
                    .help(forkSource == nil ? l.t("Нужна открытая вкладка Claude в этом проекте", "Needs an open Claude tab in this project") : "")
            }
            if direct {
                DirectWarning(text: l.directWarning)
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red)
            }
            HStack(spacing: 8) {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Начать  ⌘↩", "Start  ⌘↩"), prominent: true, busy: busy) { start() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(project == nil || busy || backend.state.askRoute(.claude) && asked == nil || trimmed.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear {
            let projects = backend.state.projects.filter { !$0.isHome }
            projectPath = initialProject.flatMap { p in backend.state.project(containing: p) }.flatMap { $0.isHome ? nil : $0.path }
                ?? projects.first?.path ?? ""
            // параллельная задача идет в Claude Code
            direct = backend.state.routeDirect(.claude)
            subscription = direct ? nil : backend.state.defaultSubscription(.claude)
            taskFocused = true
            task = ui.parallelDraft.text
            todo = ui.parallelDraft.todo
        }
        .onDisappear { ui.parallelDraft = opened ? SheetDraft() : draft.kept }
        // "спрашивать каждый раз": выбранный маршрут в те же direct и subscription, что открытие ниже
        .onChange(of: asked) {
            direct = AskRoute.direct(asked)
            subscription = AskRoute.subscription(asked)
        }
        .onChange(of: projectPath) { if forkSource == nil { fork = false } }
    }

    private var draft: SheetDraft { SheetDraft(text: task, todo: todo) }

    private func start() {
        guard let project else { return }
        var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: .claude, direct: direct,
                              subscription: direct ? nil : subscription)
        spec.remoteControl = backend.state.remoteControlDefault
        spec.todo = draft.link(in: project.path)
        busy = true
        error = nil
        let forkSid = fork ? forkSource : nil
        Task {
            error = await workspace.openParallel(spec, project: project, task: task, forkSid: forkSid, state: backend.state, l: l)
            busy = false
            if error == nil {
                opened = true
                dismiss()
            }
        }
    }
}

/// Ответ agentmeister parallel --prepare.
struct ParallelJob: Decodable {
    let path: String?
    let branch: String?
    let prompt: String?
    let flags: [String]?
    let error: String?
}

extension Workspace {
    /// Почему ветки и worktree нет, словами agentmeister.
    struct ParallelError: Error { let text: String }

    /// Ветка, worktree и вкладка для задачи: их делает agentmeister parallel --prepare, открывает ее тот, кто просил.
    func prepareParallel(_ spec: LaunchSpec, project: AppState.Project, task: String, forkSid: String? = nil,
                         l: L) async -> Result<LaunchSpec, ParallelError> {
        var args = ["parallel", task, "-p", project.path, "--prepare"]
        if let forkSid { args += ["--fork-sid", forkSid] }
        let job: ParallelJob? = await Backend.json(args)
        guard let job, job.error == nil, let path = job.path else {
            return .failure(.init(text: job?.error ?? l.t("Не получилось сделать worktree", "Couldn't create the worktree")))
        }
        var parallel = spec
        parallel.projectName = project.name + " · " + (job.branch ?? "")
        parallel.projectPath = path
        parallel.firstPrompt = job.prompt ?? task
        parallel.extraFlags = job.flags ?? []
        return .success(parallel)
    }

    /// Параллельная задача в новой вкладке. Задача из вкладки этого же проекта встает подзадачей ее агента.
    /// Возвращает текст ошибки.
    func openParallel(_ spec: LaunchSpec, project: AppState.Project, task: String, forkSid: String? = nil,
                      state: AppState, l: L) async -> String? {
        var parallel: LaunchSpec
        switch await prepareParallel(spec, project: project, task: task, forkSid: forkSid, l: l) {
        case .failure(let e): return e.text
        case .success(let ready): parallel = ready
        }
        if let current, current.spec.utility == nil, state.project(containing: current.spec.projectPath)?.path == project.path {
            parallel.parent = root(of: current).id
        }
        open(parallel)
        return nil
    }
}

/// Сегментный переключатель-капсула из макета: дорожка и светлый ползунок у выбранного.
/// Обычный делит доступную ширину поровну, compact берет ширину по подписям (контрол у правого края ряда).
struct SegmentedCapsule<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, String, Color?)]
    var compact = false
    /// Значки перед подписями.
    var icon: ((T) -> AgentBadge)?
    /// Сегменты, которые сейчас не выбрать.
    var disabled: Set<T> = []

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let on = option.0 == selection
                Button {
                    selection = option.0
                } label: {
                    HStack(spacing: 6) {
                        if let icon { icon(option.0).opacity(on ? 1 : 0.75).accessibilityHidden(true) }
                        Text(option.1)
                            .fontWeight(.medium)
                            .foregroundStyle(on ? (option.2 ?? Ink.strong) : Ink.muted)
                            .lineLimit(compact ? 1 : nil)
                    }
                        .padding(.horizontal, compact ? (icon == nil ? 14 : 11) : 0)
                        .frame(maxWidth: compact ? nil : .infinity)
                        .frame(height: 30)
                        .background(Capsule().fill(on ? Ink.thumb : .clear).shadow(color: .black.opacity(on ? 0.2 : 0), radius: 3, y: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.hoverCapsule())
                .disabled(disabled.contains(option.0))
                .opacity(disabled.contains(option.0) ? 0.45 : 1)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Ink.chip))
    }
}

extension Workspace {
    /// Запуск в один клик с маршрутом по умолчанию: палитра, меню проекта, продолжение сессии. В режиме
    /// "спрашивать каждый раз" вместо вкладки открывается лист ⌘T для этого запуска, маршрут выбирают там.
    /// Сессию, уже открытую во вкладке или в другом окне, open просто покажет, спрашивать там нечего.
    /// choose: спросить маршрут в любом режиме, прежний при этом уже выбран.
    func launch(_ spec: LaunchSpec, state: AppState, ui: UIState, choose: Bool = false) {
        if spec.needsOriModel { return askOriModel(project: spec.projectPath, ui: ui) }
        // спящая вкладка просыпается такой, какой заснула: маршрут у нее уже есть
        if !choose, spec.firstPrompt.isEmpty, let tab = sleeping(session: spec.resumeId) {
            show(tab)
            tab.wake()
            return
        }
        guard asksRoute(spec, state: state, choose: choose) else { return open(spec) }
        ui.choosingRoute = choose
        ui.pendingLaunch = spec
        ui.showNewTab = true
    }

    private func asksRoute(_ spec: LaunchSpec, state: AppState, choose: Bool = false) -> Bool {
        if !choose, spec.firstPrompt.isEmpty, sleeping(session: spec.resumeId) != nil { return false }
        let alreadyOpen = spec.resumeId.map { sid in liveElsewhere.contains(sid) || tabs.contains { $0.sessionId == sid && $0.running } } ?? false
        return (choose || state.askRoute(spec.routeTarget) || spec.lostProxy(state)) && !alreadyOpen
    }

    /// launch из окна сессий и статистики: в главном окне может быть открыт лист, и вопрос о маршруте встал бы за ним в
    /// очередь (openSheet). Вкладке без вопроса лист не мешает.
    func launchFromAnotherWindow(_ spec: LaunchSpec, state: AppState, ui: UIState) {
        guard spec.needsOriModel || asksRoute(spec, state: state) else { return launch(spec, state: state, ui: ui) }
        Self.openSheet { launch(spec, state: state, ui: ui) }
    }

    /// Ori Code без модели: вместо вкладки на openrouter/auto лист New session с Ori и выбором модели.
    func askOriModel(project: String, ui: UIState) {
        ui.newSessionProject = project
        ui.newSessionAgent = .ori
        ui.showNewSession = true
    }

    /// Терминал в один клик с маршрутом по умолчанию, как launch.
    func launchTerminal(name: String, path: String, state: AppState, ui: UIState) {
        launch(.terminal(name: name, path: path, direct: state.routeDirect(.terminal),
                         subscription: state.defaultSubscription(.terminal)), state: state, ui: ui)
    }
}

/// Маршрут в режиме "спрашивать каждый раз": ключи как у agentmeister proxy remember. vps значит по очереди
/// по всем подпискам, vps:<имя> только одна, direct напрямую.
enum AskRoute {
    static func options(_ state: AppState, _ l: L) -> [(String?, String, Color?)] {
        let proxy = state.proxy
        let subs = proxy?.choices ?? []
        var out: [(String?, String, Color?)] = subs.isEmpty
            ? [("vps", l.t("Через proxy", "Via proxy") + (proxy?.exit.map { " " + $0 } ?? ""), Ink.teal)]
            : [("vps", l.t("По очереди", "In order"), Ink.teal)]
        for s in subs {
            out.append(("vps:" + s.name, s.name + ((s.exit ?? s.country).map { " " + $0 } ?? ""), Ink.teal))
        }
        out.append(("direct", l.directly, Ink.direct))
        return out
    }

    static func direct(_ route: String?) -> Bool { route == "direct" }

    static func subscription(_ route: String?) -> String? {
        guard let route, route.hasPrefix("vps:") else { return nil }
        return String(route.dropFirst(4))
    }

    /// Ключ маршрута вкладки: так лист показывает выбранным маршрут, с которым она уже шла.
    static func key(direct: Bool, subscription: String?) -> String {
        direct ? "direct" : subscription.map { "vps:" + $0 } ?? "vps"
    }

    /// Следующий маршрут по ⇥, без выбранного первый.
    static func next(after route: String?, _ state: AppState, _ l: L) -> String? {
        let keys = options(state, l).map(\.0)
        guard let route, let i = keys.firstIndex(of: route) else { return keys.first ?? nil }
        return keys[(i + 1) % keys.count]
    }
}

/// Строка маршрута без предвыбора для режима "спрашивать каждый раз": по очереди, каждая подписка, напрямую.
struct AskRouteCapsule: View {
    @EnvironmentObject var backend: Backend
    @Binding var route: String?

    var body: some View {
        let l = L(backend.state.lang)
        SegmentedCapsule(selection: $route, options: AskRoute.options(backend.state, l))
            .accessibilityLabel(l.t("Маршрут", "Route"))
    }
}

/// Через какую подписку proxy идет новая сессия: по очереди по всем (просто -x) или только одна (-x <имя>).
/// Показывается, только когда подписок больше одной.
struct SubscriptionPicker: View {
    @Environment(\.appLang) private var lang
    @Binding var selection: String?
    let subscriptions: [AppState.Proxy.Subscription]

    var body: some View {
        let l = L(lang)
        let cascade = subscriptions.filter { $0.inCascade != false }.map(\.name)
        Picker(l.t("Подписка", "Subscription"), selection: $selection) {
            Text(l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", ")).tag(String?.none)
            Divider()
            ForEach(subscriptions, id: \.name) { s in
                Text(l.t("Только ", "Only ") + s.name + ((s.exit ?? s.country).map { " " + $0 } ?? "")).tag(Optional(s.name))
            }
        }
        .labelsHidden()
        .fixedSize()
        .help(l.t("По очереди: следующая подписка, когда в прошлой нет живых серверов. Только одна: без перехода на другие.",
                  "In order: the next subscription when the previous has no live servers. Only one: no switching."))
    }
}
