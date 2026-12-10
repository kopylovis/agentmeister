import AppKit
import SwiftUI

/// Ответ agentmeister app-state project.
struct ProjectData: Decodable {
    struct Git: Decodable {
        struct Commit: Decodable, Hashable { let sha: String; let time: Int?; let subject: String }
        let branch: String?
        let dirty: Int
        let commits: [Commit]
    }

    struct Last: Decodable {
        let id: String
        let title: String
        let last: Double?
        let size: Int?
        let summary: String
    }

    struct Todo: Decodable, Hashable {
        let n: Int?
        let text: String
        let done: Bool
    }

    struct Parallel: Decodable, Hashable {
        let branch: String
        let task: String
        let ahead: String?
        let dirty: Int
        let running: Bool
        let path: String
    }

    struct Tools: Decodable {
        let releaseSince: String?
        let gradle: Bool?
    }

    let path: String
    let name: String
    let git: Git?
    let last: Last?
    let todos: [Todo]?
    let parallel: [Parallel]?
    let tools: Tools?
}

/// Недописанный первый запрос с экрана проекта, по пути проекта: ушли в другой проект и вернулись, текст и картинки
/// на месте. Хранится в UserDefaults и переживает перезапуск. Демо пишет только в память.
@MainActor
enum ProjectDrafts {
    struct Draft: Codable, Equatable {
        var text = ""
        var images: [String] = []
    }

    private static let key = "projectDrafts"
    private static var cache: [String: Draft] = {
        guard !Demo.active, let data = UserDefaults.standard.data(forKey: key),
              let drafts = try? JSONDecoder().decode([String: Draft].self, from: data) else { return [:] }
        return drafts
    }()

    /// Картинки из временной папки могли пропасть после перезагрузки, такие не возвращаем.
    static func get(_ path: String) -> (text: String, images: [URL]) {
        let draft = cache[path] ?? Draft()
        let images = draft.images.filter { FileManager.default.fileExists(atPath: $0) }.map { URL(fileURLWithPath: $0) }
        return (draft.text, images)
    }

    static func set(_ path: String, text: String, images: [URL]) {
        let draft = Draft(text: text, images: images.map(\.path))
        guard cache[path, default: Draft()] != draft else { return }
        cache[path] = draft.text.isEmpty && draft.images.isEmpty ? nil : draft
        guard !Demo.active, let data = try? JSONEncoder().encode(cache) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }
}

/// Экран проекта. Слева поле новой сессии и список сессий, справа действия и инструменты, бэклог,
/// параллельные задачи и коммиты. Открывается кликом по проекту в боковой панели и закрывается
/// при переходе к вкладке.
struct ProjectView: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let path: String
    @State private var data: ProjectData?
    @ObservedObject private var runs = CommandRuns.shared
    @State private var newTask = ""
    /// Ширина экрана: от нее зависит, две колонки или одна.
    @State private var width: CGFloat = 1000
    @State private var moreSessions = false

    // поле новой сессии
    @State private var prompt = ""
    @State private var images: [URL] = []
    @State private var agent: LaunchSpec.Agent = .claude
    /// Вместо агента вкладка терминала в папке проекта. Текст из поля она выполняет первой командой.
    @State private var terminal = false
    @State private var direct = false
    @State private var subscription: String?
    /// Режим "спрашивать каждый раз": выбран ли маршрут в меню. Пока нет, начать нельзя.
    @State private var routePicked = false
    @State private var asParallel = false
    @State private var starting = false
    @State private var startError: String?
    @FocusState private var promptFocused: Bool

    var l: L { L(backend.state.lang) }

    private var project: AppState.Project? { backend.state.projects.first { $0.path == path } }
    private var name: String { project?.name ?? (path as NSString).lastPathComponent }

    var body: some View {
        ScrollView {
            Group {
                if width >= 760 {
                    VStack(alignment: .leading, spacing: 24) {
                        header
                        HStack(alignment: .top, spacing: 28) {
                            VStack(alignment: .leading, spacing: 26) { composer; sessions }
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                            VStack(alignment: .leading, spacing: 26) { actions; details }
                                .frame(width: min(380, max(290, width * 0.32)), alignment: .topLeading)
                        }
                    }
                } else {
                    VStack(alignment: .leading, spacing: 24) {
                        header; composer; actions; sessions; details
                    }
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 26)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        }
        .task(id: path) {
            (prompt, images) = ProjectDrafts.get(path)
            startError = nil
            asParallel = false
            agent = AgentPrefs.preferredAgent
            routePicked = false
            defaultRoute()
            await reload()
        }
        // у агентов и терминала свои маршруты по умолчанию: пока маршрут не выбран руками, он следует за выбором
        .onChange(of: target) { if !routePicked { defaultRoute() } }
        // черновик пишется под текущий путь. При смене проекта поле меняет .task выше, уже после смены path,
        // поэтому текст одного проекта не попадает в черновик другого
        .onChange(of: prompt) { ProjectDrafts.set(path, text: prompt, images: images) }
        .onChange(of: images) { ProjectDrafts.set(path, text: prompt, images: images) }
        // Esc закрывает экран проекта и возвращает вкладки. Листы и поповеры живут в своих окнах,
        // так что там Esc закрывает их, а не этот экран.
        .background {
            Button("") { ui.projectScreen = nil }
                .keyboardShortcut(.cancelAction)
                .hidden()
                .accessibilityHidden(true)
        }
    }

    private func reload() async {
        data = await Backend.json(["app-state", "project", path])
    }

    // MARK: - Шапка

    private var header: some View {
        let openTabs = workspace.tabs.filter { $0.running && $0.spec.utility == nil
            && backend.state.project(containing: $0.spec.projectPath)?.path == path }
        return HStack(alignment: .center, spacing: 14) {
            ProjectIconView(path: path, size: 44)
            VStack(alignment: .leading, spacing: 4) {
                Text(name).font(.system(size: 24, weight: .semibold))
                Text([tilde(path), data?.git?.branch, data?.git.map { $0.dirty == 0 ? l.t("без изменений", "clean") : "±\($0.dirty)" }]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Ink.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if let first = openTabs.first {
                Button {
                    workspace.selected = first.id
                    ui.projectScreen = nil
                } label: {
                    HStack(spacing: 7) {
                        Circle().fill(Ink.tealDot).frame(width: 7, height: 7)
                        Text(l.count(openTabs.count, "вкладка открыта", "вкладки открыты", "вкладок открыто", "open tab", "open tabs"))
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.teal)
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .background(Capsule().fill(Ink.tealChip))
                    .contentShape(Capsule())
                }
                .buttonStyle(.hoverCapsule(.overlay))
                .help(l.t("Перейти к вкладке", "Go to the tab"))
            }
        }
    }

    // MARK: - Новая сессия

    private var composer: some View {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let exit = backend.state.proxy?.exit
        return VStack(alignment: .leading, spacing: 10) {
            // заголовок поля, справа кнопка перевода (у терминала ее нет)
            HStack(spacing: 8) {
                Text(terminal ? l.t("Терминал в \(name)", "Terminal in \(name)")
                     : asParallel ? l.t("Параллельная задача в \(name)", "Parallel task in \(name)")
                                : l.t("Новая сессия в \(name)", "New session in \(name)"))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
                Spacer(minLength: 8)
                if !terminal {
                    PromptAttachButton(images: $images, l: l)
                    TranslateFieldButton(text: $prompt)
                }
            }
            TextEditor(text: $prompt)
                .font(terminal ? .system(size: 13, design: .monospaced) : .system(size: 14))
                .scrollContentBackground(.hidden)
                .focused($promptFocused)
                .acceptsPastedImages($images, enabled: !terminal)
                .frame(height: 64)
                .overlay(alignment: .topLeading) {
                    if prompt.isEmpty {
                        Text(terminal
                             ? l.t("Команда, которую выполнить в папке проекта. Можно оставить пустым, тогда просто shell.",
                                   "A command to run in the project folder. Leave it empty for a plain shell.")
                             : asParallel
                             ? l.t("Что сделать в своей ветке. Без задачи параллельную не начать.",
                                   "What to do in its own branch. A parallel task needs one.")
                             : l.t("Что сделать агенту. Текст станет первым запросом, можно оставить пустым.",
                                   "What should the agent do? The text becomes the first prompt, or leave it empty."))
                            .font(.system(size: 14))
                            .foregroundStyle(Ink.faint)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                }
            if !terminal { PromptImageStrip(images: $images, l: l) }
            // в узком окне подпись флажка не помещается в строку с кнопками и ломалась по буквам, тогда флажок
            // уходит отдельной строкой под кнопки
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    agentMenu
                    routeMenu(exit)
                    parallelToggle.fixedSize()
                    Spacer(minLength: 8)
                    startButton(trimmed)
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        agentMenu
                        routeMenu(exit)
                        Spacer(minLength: 8)
                        startButton(trimmed)
                    }
                    parallelToggle.fixedSize(horizontal: false, vertical: true)
                }
            }
            if let startError {
                Text(startError).font(.system(size: 12)).foregroundStyle(Ink.red)
            } else if direct {
                Text(l.directWarning).font(.system(size: 11)).foregroundStyle(Ink.amber)
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(promptFocused ? Ink.modeOnBorder : Ink.hairline))
    }

    private var agentMenu: some View {
        Menu {
            Button("Claude Code") { agent = .claude; terminal = false }
            Button("Codex") { agent = .codex; terminal = false; asParallel = false }
            Button("Antigravity") { agent = .agy; terminal = false; asParallel = false }
            Button(l.t("Терминал", "Terminal")) { terminal = true; asParallel = false }
        } label: {
            if terminal {
                chip(l.t("Терминал", "Terminal"), fg: Ink.text2, bg: Ink.chip)
            } else {
                chip(agent.name,
                     fg: agent == .agy ? Ink.text2 : agent == .codex ? Ink.codexBadge : Ink.claudeBadge,
                     bg: agent == .agy ? Ink.chip : agent == .codex ? Ink.codexBadgeBg : Ink.claudeBadgeBg)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.hoverCapsule(.overlay))
        .menuIndicator(.hidden)
        .fixedSize()
        .help(l.agent)
    }

    private func routeMenu(_ exit: String?) -> some View {
        Menu {
            let subs = backend.state.proxy?.choices ?? []
            if subs.isEmpty {
                Button(l.t("Через proxy", "Via proxy") + (exit.map { " " + $0 } ?? "")) { direct = false; routePicked = true }
            } else {
                let cascade = subs.filter { $0.inCascade != false }.map(\.name)
                Button(l.t("Через proxy по очереди: ", "Via proxy in order: ") + cascade.joined(separator: ", ")) {
                    direct = false
                    subscription = nil
                    routePicked = true
                }
                ForEach(subs, id: \.name) { s in
                    Button(l.t("Только ", "Only ") + s.name + ((s.exit ?? s.country).map { " " + $0 } ?? "")) {
                        direct = false
                        subscription = s.name
                        routePicked = true
                    }
                }
                Divider()
            }
            Button(l.directly) { direct = true; routePicked = true }
        } label: {
            if asking {
                chip(l.t("Маршрут?", "Route?"), fg: Ink.amber, bg: Ink.amberDot.opacity(0.16))
            } else {
                chip(direct ? l.directly : subscription.map { "proxy " + $0 } ?? "proxy" + (exit.map { " " + $0 } ?? ""),
                     fg: direct ? Ink.direct : Ink.teal,
                     bg: direct ? Ink.amberDot.opacity(0.16) : Ink.tealChip)
            }
        }
        .menuStyle(.button)
        .buttonStyle(.hoverCapsule(.overlay))
        .menuIndicator(.hidden)
        .fixedSize()
        .help(asking ? l.t("Выбери подписку или напрямую", "Pick a subscription or direct") : direct ? l.directWarning : l.route)
    }

    /// Режим "спрашивать каждый раз", а маршрут еще не выбран.
    private var asking: Bool { backend.state.askRoute(target) && !routePicked }

    /// Чей маршрут по умолчанию: выбранного агента или терминала.
    private var target: RouteTarget { terminal ? .terminal : RouteTarget(agent) }

    private func defaultRoute() {
        direct = backend.state.routeDirect(target)
        subscription = direct ? nil : backend.state.defaultSubscription(target)
    }

    private var parallelToggle: some View {
        Toggle(l.t("В своем worktree, параллельной задачей", "In its own worktree, as a parallel task"), isOn: $asParallel)
            .toggleStyle(.checkbox)
            .font(.system(size: 12))
            .foregroundStyle(agent == .claude && !terminal ? Ink.text2 : Ink.faint)
            .disabled(agent != .claude || terminal)
            .help(agent == .claude
                  ? l.t("Своя ветка и worktree. Готовую задачу вливают в исходную ветку, через PR или выбрасывают.",
                        "Its own branch and worktree. Finish by merging into the original branch, through a PR, or by dropping it.")
                  : l.t("Параллельные задачи пока только у Claude Code", "Parallel tasks are Claude Code only for now"))
            .padding(.leading, 4)
    }

    private func startButton(_ trimmed: String) -> some View {
        PillButton(title: l.t("Начать  ⌘↩", "Start  ⌘↩"), prominent: true, busy: starting) { start() }
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(project == nil || starting || asking || (asParallel && trimmed.isEmpty))
    }

    private func chip(_ text: String, fg: Color, bg: Color) -> some View {
        HStack(spacing: 5) {
            Text(text)
            Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
        }
        .font(.system(size: 12))
        .foregroundStyle(fg)
        .padding(.horizontal, 11)
        .frame(height: 26)
        .background(Capsule().fill(bg))
        .contentShape(Capsule())
    }

    private func start() {
        guard let project else { return }
        if terminal {
            workspace.openTerminal(name: project.name, path: project.path, direct: direct, state: backend.state, command: prompt,
                                   subscription: subscription)
            prompt = ""
            // экран закрывается в той же транзакции, onChange может не успеть, поэтому черновик стираем сами
            ProjectDrafts.set(path, text: "", images: [])
            ui.projectScreen = nil
            return
        }
        var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: agent, direct: direct,
                              subscription: direct ? nil : subscription)
        spec.remoteControl = agent == .claude && backend.state.remoteControlDefault
        spec.images = images.map(\.path)
        let task = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        startError = nil
        guard asParallel else {
            spec.firstPrompt = task
            workspace.open(spec)
            prompt = ""
            images = []
            ProjectDrafts.set(path, text: "", images: [])
            ui.projectScreen = nil
            return
        }
        starting = true
        let from = path
        Task {
            startError = await workspace.openParallel(spec, project: project, task: task, state: backend.state, l: l)
            starting = false
            if startError == nil {
                // пока шел запуск, могли уйти в другой проект: стираем черновик того, откуда начинали
                ProjectDrafts.set(from, text: "", images: [])
                // self здесь копия с прежним path, текущий проект на экране знает только ui
                if ui.projectScreen == from {
                    prompt = ""
                    images = []
                }
                ui.projectScreen = nil
            }
        }
    }

    // MARK: - Сессии

    private var sessions: some View {
        let all = project.map { backend.state.sessions(in: $0) } ?? []
        let shown = all.prefix(moreSessions ? 40 : 6)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline) {
                heading(l.t("Сессии", "Sessions"))
                Spacer()
                if all.count > 6 {
                    Button(moreSessions ? l.t("Свернуть", "Fewer") : l.t("Еще", "More")) { moreSessions.toggle() }
                        .buttonStyle(.textLink)
                        .font(.system(size: 12))
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
            if let project, !all.isEmpty {
                ForEach(shown) { session in
                    // хвост переписки только у закрытой: у идущей во вкладке он меняется на глазах и ничего не говорит
                    let open = workspace.tabs.contains { $0.sessionId == session.id && $0.running }
                    ProjectSessionRow(session: session, project: project,
                                      summary: !open && session.id == data?.last?.id ? data?.last?.summary : nil)
                }
            } else {
                Text(l.t("Сессий в этом проекте пока нет. Напишите задачу выше, чтобы начать первую.",
                         "No sessions in this project yet. Write a task above to start the first one."))
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.muted)
                    .padding(.horizontal, 12)
            }
        }
    }

    // MARK: - Действия и инструменты

    private var actions: some View {
        VStack(alignment: .leading, spacing: 6) {
            actionButton(l.t("Новая сессия…", "New session…"), icon: "plus", shortcut: .newSession, prominent: true) {
                ui.newSessionProject = path
                ui.showNewSession = true
            }
            actionButton(l.t("Параллельная задача…", "Parallel task…"), icon: "arrow.triangle.branch", shortcut: .parallel) {
                ui.newSessionProject = path
                ui.showParallel = true
            }
            SectionCaption(text: l.t("ИНСТРУМЕНТЫ", "TOOLS"))
                .padding(.top, 14)
                .padding(.horizontal, 12)
                .padding(.bottom, 2)
            toolRow(l.t("Спросить другой проект", "Ask another project"), l.t("Отдельный Claude только на чтение", "A separate read-only Claude"),
                    ShortcutStore.shared.label(.ask)) { typeOrOpen("/ask ") }
            toolRow(l.t("Снимок окна", "Window screenshot"), l.t("Simulator, Chrome, любое приложение", "Simulator, Chrome, any app"),
                    ShortcutStore.shared.label(.shot)) { typeOrOpen("/shot ") }
            toolRow(l.t("Заметки к релизу", "Release notes"), l.t("\"Что нового\" для fastlane на языках проекта", "\"What's new\" for fastlane in the project's languages"),
                    data?.tools?.releaseSince.map { l.t("с ", "since ") + $0 } ?? "") { openWithPrompt("/release-notes") }
            toolRow(l.t("Устаревшие зависимости", "Outdated dependencies"), l.t("Gradle и libs.versions.toml", "Gradle and libs.versions.toml"),
                    data?.tools?.gradle == true ? "" : l.t("нет Gradle", "no Gradle"), enabled: data?.tools?.gradle == true) {
                CommandRuns.shared.start(["deps", path], title: l.t("Устаревшие зависимости", "Outdated dependencies"),
                                         icon: "shippingbox", host: .main, sheet: true)
            }
        }
    }

    private func actionButton(_ title: String, icon: String, shortcut: ShortcutAction, prominent: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 13, weight: .semibold)).frame(width: 16)
                Text(title).fontWeight(prominent ? .semibold : .regular)
                Spacer()
                Text(ShortcutStore.shared.label(shortcut)).font(.system(size: 12)).opacity(0.75)
            }
            .font(.system(size: 13))
            .foregroundStyle(prominent ? Color.white : Ink.text)
            .padding(.horizontal, 14)
            .frame(height: 42)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(prominent ? Color.accentColor : Ink.chip))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(12, .overlay))
    }

    private func toolRow(_ title: String, _ desc: String, _ meta: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(enabled ? Ink.text2 : Ink.faint)
                Spacer()
                Text(meta).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12)
            .frame(height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(10))
        .disabled(!enabled)
        .help(desc)
    }

    // MARK: - Бэклог, параллельные задачи, коммиты

    @ViewBuilder private var details: some View {
        if let data {
            backlog(data)
            parallel(data)
            commits(data)
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity)
        }
    }

    private func heading(_ title: String, _ trailing: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 14, weight: .semibold))
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 12)).foregroundStyle(Ink.faint) }
        }
    }

    private func backlog(_ d: ProjectData) -> some View {
        let todos = d.todos ?? []
        let open = todos.filter { !$0.done }.count
        return VStack(alignment: .leading, spacing: 10) {
            heading(l.t("Бэклог", "Backlog"), l.t("открыто \(open)", "\(open) open"))
                .help(l.t("Тот же бэклог видят /todo и агенты через MCP.", "The same backlog is shared with /todo and with agents through MCP."))
            TextField(l.t("Добавить задачу", "Add a task"), text: $newTask)
                .textFieldStyle(.roundedBorder)
                .onSubmit(addTask)
            ForEach(todos, id: \.self) { item in
                HStack(alignment: .top, spacing: 8) {
                    Button {
                        if let n = item.n { run(["todo", "-p", path, "done", String(n)]) }
                    } label: {
                        Image(systemName: item.done ? "checkmark.square.fill" : "square")
                            .foregroundStyle(item.done ? Ink.faint : Ink.muted)
                    }
                    .buttonStyle(.hover(4))
                    .disabled(item.done)
                    Text(item.text)
                        .font(.system(size: 12))
                        .strikethrough(item.done)
                        .foregroundStyle(item.done ? Ink.faint : Ink.text)
                    Spacer()
                    if let n = item.n {
                        Text("#\(n)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
                    }
                }
            }
        }
    }

    private func parallel(_ d: ProjectData) -> some View {
        let items = d.parallel ?? []
        return VStack(alignment: .leading, spacing: 10) {
            heading(l.t("Параллельные задачи", "Parallel tasks"), items.isEmpty ? l.t("ни одной", "none") : nil)
                .help(l.t("Каждая задача живет в своей ветке и worktree. Завершить можно слиянием в исходную ветку, через PR с ожиданием CI или выбросить. После этого worktree и ветка убираются.",
                          "Each task lives in its own branch and worktree. Finish by merging into the original branch, through a PR that waits for CI, or by dropping it. The worktree and branch are removed afterwards."))
            ForEach(items, id: \.self) { e in
                let tabOpen = workspace.tabs.contains { $0.spec.projectPath == e.path && $0.running }
                let ahead = Int(e.ahead ?? "") ?? 0
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        GlowDot(color: e.running ? Ink.tealDot : Color(hex: 0x7C8BFF), glow: e.running)
                        Text(e.branch).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                        Spacer()
                        Text(e.running ? l.t("идет", "running") : l.t("готово", "done"))
                            .font(.system(size: 11)).foregroundStyle(e.running ? Ink.teal : Ink.muted)
                    }
                    if !e.task.isEmpty { Text(e.task).font(.system(size: 12)).lineLimit(2) }
                    Text([l.count(ahead, "коммит", "коммита", "коммитов", "commit", "commits"),
                          tabOpen ? l.t("вкладка открыта", "tab open") : e.running ? l.t("сессия идет", "session running") : l.t("сессия закрыта", "session closed"),
                          e.dirty > 0 ? l.t("незакоммичено \(e.dirty)", "\(e.dirty) uncommitted") : nil]
                            .compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11)).foregroundStyle(Ink.muted)
                    HStack(spacing: 6) {
                        Button(l.t("Открыть вкладку", "Open tab")) {
                            var spec = LaunchSpec(projectName: name + " · " + e.branch, projectPath: e.path)
                            spec.applyDefaultRoute(backend.state)
                            workspace.launch(spec, state: backend.state, ui: ui)
                            ui.projectScreen = nil
                        }
                        .buttonStyle(PillStyle(small: true))
                        .disabled(tabOpen)
                        if let run = finishing(e.branch), run.phase == .running {
                            Button { CommandRuns.shared.show(run) } label: {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.mini)
                                    Text(run.title).lineLimit(1)
                                }
                            }
                            .buttonStyle(PillStyle(small: true))
                            .help(run.command)
                        } else {
                            Menu(l.t("Завершить…", "Finish…")) {
                                Button(l.t("Через PR, дождаться CI и слить", "Through a PR, wait for CI and merge")) { finish("pr", e.branch) }
                                Button(l.t("Влить локально", "Merge locally")) { finish("merge", e.branch) }
                                Divider()
                                Button(l.t("Выбросить", "Drop"), role: .destructive) { finish("drop", e.branch) }
                            }
                            .menuStyle(.button)
                            .buttonStyle(PillStyle(small: true))
                            .fixedSize()
                        }
                    }
                    if let run = finishing(e.branch), run.phase == .failed {
                        Text(run.stopped ? l.t("Остановлено", "Stopped") : run.reason ?? l.t("Команда не прошла", "The command failed"))
                            .font(.system(size: 12)).foregroundStyle(Ink.red)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(l.t("Весь вывод", "Full output")) { CommandRuns.shared.show(run) }
                            .buttonStyle(.link).font(.system(size: 12))
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
            }
        }
    }

    @ViewBuilder private func commits(_ d: ProjectData) -> some View {
        if let commits = d.git?.commits, !commits.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                heading(l.t("Последние коммиты", "Recent commits"))
                ForEach(commits, id: \.self) { c in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(c.sha).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.link)
                        Text(c.subject).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1)
                    }
                    .help(c.subject)
                }
            }
        }
    }

    // MARK: - Запуск

    private func openWithPrompt(_ prompt: String) {
        var spec = LaunchSpec(projectName: name, projectPath: path)
        spec.applyDefaultRoute(backend.state)
        spec.firstPrompt = prompt
        workspace.launch(spec, state: backend.state, ui: ui)
        ui.projectScreen = nil
    }

    /// Вписать команду в открытую вкладку Claude этого проекта, иначе открыть новую с ней.
    private func typeOrOpen(_ command: String) {
        if let tab = workspace.tabs.first(where: { $0.spec.projectPath == path && $0.spec.agent == .claude && $0.spec.utility == nil && $0.running }) {
            workspace.selected = tab.id
            tab.type(command)
            ui.projectScreen = nil
        } else {
            openWithPrompt(command)
        }
    }

    /// Последняя команда parallel этой ветки этого проекта.
    private func finishing(_ branch: String) -> CommandRun? {
        runs.latest { $0.count == 5 && $0[0] == "parallel" && $0[2] == branch && $0[4] == path }
    }

    /// Завершить параллельную задачу без вкладки терминала. PR ждет CI минутами, его вывод идет в лист,
    /// слияние и выброс короткие и показывают себя прямо в строке задачи.
    private func finish(_ action: String, _ branch: String) {
        let title = ["pr": l.t("Через PR, дождаться CI и слить", "Through a PR, wait for CI and merge"),
                     "merge": l.t("Вливаю локально", "Merging locally"),
                     "drop": l.t("Выбрасываю", "Dropping")][action] ?? action
        CommandRuns.shared.start(["parallel", action, branch, "-p", path], title: title, icon: "arrow.triangle.merge",
                                 host: .main, sheet: action == "pr") { await reload() }
    }

    private func addTask() {
        let text = newTask.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        newTask = ""
        run(["todo", "-p", path, "add", text])
    }

    private func run(_ args: [String]) {
        Task {
            _ = await backend.perform(args)
            await reload()
        }
    }
}

/// Сессия в списке экрана проекта. Открытая во вкладке переключает на вкладку, закрытая продолжается
/// кнопкой или показывает переписку по клику.
struct ProjectSessionRow: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let session: AppState.Session
    let project: AppState.Project
    /// Хвост переписки последней сессии, у остальных нет.
    let summary: String?
    @State private var hover = false

    var l: L { L(backend.state.lang) }

    var body: some View {
        let tab = workspace.tabs.first { $0.sessionId == session.id && $0.running }
        let live = backend.state.live.first { $0.sessionId == session.id }
        let status = tab?.status ?? live?.status
        let elsewhere = live != nil && tab == nil
        let meta = tab != nil ? l.t("открыта во вкладке", "open in a tab")
            : elsewhere ? l.t("открыта в другом окне", "open in another window")
            : l.agoLong(session.mtime) + " · " + ByteCountFormatter.string(fromByteCount: Int64(session.size), countStyle: .file)
        HStack(spacing: 12) {
            Button {
                if tab != nil {
                    resume()
                } else {
                    ui.projectScreen = nil
                    ui.sessionPreview = session.id
                }
            } label: {
                HStack(alignment: .center, spacing: 12) {
                    SessionDot(status: status, open: status != nil || tab != nil, size: 8)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            AgentBadge(agent: session.kind == .codex ? .codex : .claude, size: 14)
                            Text(session.title.isEmpty ? l.untitled : session.title)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Ink.text)
                                .lineLimit(1)
                        }
                        Text(meta)
                            .font(.system(size: 12))
                            .foregroundStyle(tab != nil ? Ink.teal : Ink.muted)
                        if let summary, !summary.isEmpty {
                            Text(summary).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if tab != nil {
                PillButton(title: l.t("К вкладке", "Go to tab"), small: true) { resume() }
            } else if !elsewhere && hover {
                PillButton(title: l.resume, prominent: true, small: true) { resume() }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(tab != nil ? Ink.card : hover ? Ink.hover : .clear))
        .onHover { hover = $0 }
        .contextMenu {
            if !elsewhere { Button(l.resume) { resume() } }
            Button(l.t("Показать переписку", "Show the conversation")) {
                ui.projectScreen = nil
                ui.sessionPreview = session.id
            }
        }
        .help(elsewhere ? l.t("Открыта в другом окне", "Open in another window")
              : tab != nil ? l.t("Перейти к вкладке", "Go to the tab")
              : l.t("Показать переписку, продолжить оттуда", "Show the conversation and resume from there"))
    }

    private func resume() {
        ui.projectScreen = nil
        workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state, ui: ui)
    }
}
