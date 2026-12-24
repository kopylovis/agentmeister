import AppKit
import SwiftUI

/// Строка библиотеки: сохраненная сессия или найденная поиском.
struct LibraryRow: Identifiable, Hashable {
    let id: String
    let title: String
    let home: String
    let time: Double?
    let size: Int?
    let hits: [SearchResults.Hit]
    let count: Int
    var agent: LaunchSpec.Agent = .claude

    var project: String { (home as NSString).lastPathComponent }
}

/// Окно "Сессии" по макету Sessions.dc.html: проекты и фильтры слева, поиск и список посередине,
/// превью с действиями справа. Замена agentmeister sessions.
struct LibraryView: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @State private var cleaning = false
    @EnvironmentObject var workspace: Workspace
    @Environment(\.openWindow) private var openWindow

    // запрос и выбранная сессия переживают закрытие окна и перезапуск
    @AppStorage("libraryQuery") private var query = ""
    /// Путь проекта, "!open" для открытых сейчас, "!gone" для сессий без папки проекта, nil для всех.
    @State private var filter: String?
    @State private var found: SearchResults?
    @State private var searching = false
    @AppStorage("librarySelection") private var storedSelection = ""
    @State private var selection: String?
    /// all, claude или codex: переключатель над списком.
    @AppStorage("libraryAgent") private var agentFilter = "all"

    var l: L { L(backend.state.lang) }

    /// Сессия спящей вкладки тоже открыта, хотя в реестре Claude Code ее нет.
    private var liveIds: Set<String> {
        Set(liveSessions.list.compactMap(\.sessionId) + workspace.tabs.filter(\.asleep).compactMap(\.sessionId))
    }
    private var goneIds: Set<String> { Set(backend.state.sessions.filter { $0.cwdExists == false }.map(\.id)) }

    /// Строки списка. Body считает их один раз: раньше это был проход по всем сессиям три раза на каждую букву
    /// в поле поиска.
    private func makeRows(live: Set<String>) -> [LibraryRow] {
        var all: [LibraryRow]
        let q = query.trimmingCharacters(in: .whitespaces)
        if q.isEmpty {
            all = backend.state.sessions.map {
                LibraryRow(id: $0.id, title: $0.title, home: $0.cwd, time: $0.mtime, size: $0.size, hits: [], count: 0, agent: $0.kind)
            }
        } else {
            all = (found?.results ?? []).map {
                LibraryRow(id: $0.id, title: $0.title, home: $0.home, time: $0.last, size: $0.size, hits: $0.hits, count: $0.count)
            }
            // поиск по переписке знает только Claude Code, треды Codex ищем по названию
            all += backend.state.sessions.filter { $0.kind == .codex && $0.title.localizedCaseInsensitiveContains(q) }.map {
                LibraryRow(id: $0.id, title: $0.title, home: $0.cwd, time: $0.mtime, size: $0.size, hits: [], count: 0, agent: .codex)
            }
        }
        if agentFilter != "all" { all = all.filter { $0.agent.rawValue == agentFilter } }
        switch filter {
        case nil: return all
        case "!open": return all.filter { live.contains($0.id) }
        case "!gone":
            let gone = goneIds
            return all.filter { gone.contains($0.id) }
        case let path?:
            let project = backend.state.projects.first { $0.path == path } ?? AppState.Project(name: "", path: path)
            return all.filter { project.contains($0.home) }
        }
    }

    /// Агент из переключателя над списком, nil для всех.
    private var agentKind: LaunchSpec.Agent? { LaunchSpec.Agent(rawValue: agentFilter) }
    /// Сессии выбранного агента: по ним считаются цифры слева, как и строки списка.
    private var agentSessions: [AppState.Session] {
        agentKind.map { agent in backend.state.sessions.filter { $0.kind == agent } } ?? backend.state.sessions
    }

    /// Проекты, где есть сессии любого агента, и число сессий выбранного агента.
    private var projectsWithSessions: [(AppState.Project, Int)] {
        backend.state.projects.compactMap { p in
            guard !backend.state.sessions(in: p).isEmpty else { return nil }
            return (p, backend.state.sessions(in: p, agent: agentKind).count)
        }
    }

    var body: some View {
        // множества и строки один раз на перерисовку: свойство liveIds строило Set заново для каждой строки
        let live = liveIds
        let rows = makeRows(live: live)
        NavigationSplitView {
            VStack(spacing: 0) {
                filterList(live: live)
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.faint)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } content: {
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
                    TextField(l.t("Слова из переписки, любой проект", "Words from any conversation, any project"), text: $query)
                        .textFieldStyle(.plain)
                        .accessibilityLabel(l.t("Поиск по всем сессиям", "Search all sessions"))
                    if found != nil, !query.isEmpty {
                        // строки списка: Claude Code по переписке, Codex по названию, с фильтрами
                        let n = rows.count
                        Text(l.t("найдено \(n)", "\(n) found"))
                            .font(.system(size: 11)).foregroundStyle(Ink.faint)
                    } else if searching {
                        ProgressView().controlSize(.small)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 40)
                .glassEffect(.regular, in: .capsule)
                // в узкой колонке название не сжимается до "…": переключатель и кнопка уходят на строку ниже
                ViewThatFits(in: .horizontal) {
                    HStack {
                        listTitle
                        Spacer(minLength: 8)
                        listControls
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        listTitle
                        HStack {
                            listControls
                            Spacer(minLength: 0)
                        }
                    }
                }
                let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                // id без повторов: ForEach в SelectList различает строки по id
                let ids = { var seen = Set<String>(); return rows.map(\.id).filter { seen.insert($0).inserted } }()
                SelectList(ids, selection: $selection) { id in
                    if let row = byId[id] {
                        LibraryRowView(row: row, query: query, open: live.contains(row.id))
                    }
                }
                .overlay {
                    if rows.isEmpty {
                        if searching {
                            ProgressView()
                        } else if !query.isEmpty {
                            ContentUnavailableView.search(text: query)
                        } else {
                            ContentUnavailableView(l.t("Сессий нет", "No sessions"), systemImage: "tray")
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .navigationSplitViewColumnWidth(min: 380, ideal: 480, max: 680)
        } detail: {
            if let selection {
                SessionDetail(id: selection, onOpened: { openWindow(id: "main") }) {
                    self.selection = nil
                    if !query.isEmpty { Task { found = await backend.search(query) } }
                }
                // у каждой сессии свое состояние: запоздавший ответ прежней не попадет в новую
                .id(selection)
            } else {
                ContentUnavailableView(l.t("Выбери сессию", "Pick a session"), systemImage: "text.bubble")
            }
        }
        .navigationTitle(l.t("Сессии", "Sessions"))
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { found = nil; searching = false; return }
            searching = true
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let result = await backend.search(q)
            guard !Task.isCancelled else { return }
            found = result
            searching = false
        }
        .onChange(of: selection) { storedSelection = selection ?? "" }
        .onAppear { if selection == nil, !storedSelection.isEmpty { selection = storedSelection } }
        .frame(minWidth: 1000, minHeight: 580)
        .commandSheets(.library)
        .sheet(isPresented: $cleaning) { CleanSessionsSheet() }
        // демо sessions-clean: лист уборки поверх библиотеки
        .task { if Demo.active && Demo.scene == "sessions-clean" { try? await Task.sleep(for: .seconds(1)); cleaning = true } }
        .onAppear { WindowMemory.set("library", open: true) }
        .onDisappear { WindowMemory.set("library", open: false) }
    }

    /// Проекты и фильтры слева. ScrollView вместо List: List на macOS 26 уходит в бесконечный пересчет
    /// ограничений (SelectList). "" это все проекты: у SelectList выделение nil значит "ничего не выбрано".
    private func filterList(live: Set<String>) -> some View {
        let projects = projectsWithSessions
        let counts = Dictionary(projects.map { ($0.0.path, $0.1) }, uniquingKeysWith: { a, _ in a })
        let names = Dictionary(projects.map { ($0.0.path, $0.0.name) }, uniquingKeysWith: { a, _ in a })
        let sessions = agentSessions
        let ids: [String] = [""] + projects.map { $0.0.path } + ["!open", "!gone"]
        let pick = Binding<String?>(get: { filter ?? "" }, set: { filter = $0 == "" ? nil : $0 })
        let show = l.t("Показать", "Show")
        let projectsCaption = l.projects
        return SelectList(ids, selection: pick, header: { (id: String) -> String? in
            id == "" ? projectsCaption : id == "!open" ? show : nil
        }) { (id: String) in
            switch id {
            case "": filterRow(l.t("Все проекты", "All projects"), "tray.full", sessions.count)
            case "!open": filterRow(l.t("Открытые сейчас", "Open now"), "dot.radiowaves.left.and.right",
                                    sessions.filter { live.contains($0.id) }.count)
            case "!gone": filterRow(l.t("Проекта больше нет", "Project folder gone"), "folder.badge.questionmark",
                                    sessions.filter { $0.cwdExists == false }.count)
            default: filterRow(names[id] ?? "", "folder", counts[id] ?? 0)
            }
        }
    }

    private func filterRow(_ title: String, _ icon: String, _ count: Int) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Ink.muted).frame(width: 18)
            Text(title).lineLimit(1)
            Spacer(minLength: 4)
            Text("\(count)").font(.system(size: 11)).foregroundStyle(Ink.faint).monospacedDigit()
        }
        .frame(minHeight: 22)
    }

    private var listTitle: some View {
        Text(filterTitle).font(.system(size: 13, weight: .semibold)).lineLimit(1)
    }

    private var listControls: some View {
        HStack {
            SegmentedCapsule(selection: $agentFilter, options: [("all", l.t("Все", "All"), nil),
                                                                ("claude", "Claude Code", nil), ("codex", "Codex", nil)])
                .font(.system(size: 12))
                .frame(width: 250)
                .accessibilityLabel(l.agent)
            Button(l.t("Очистить лишние", "Clean up")) { cleaning = true }
                .buttonStyle(PillStyle(small: true))
                .help(l.t("Битые ссылки, сессии без ответа, папки удаленных проектов. Сначала покажет список.",
                          "Broken links, sessions without a reply, folders of deleted projects. Shows the list first."))
        }
    }

    private var filterTitle: String {
        switch filter {
        case nil: return l.t("Все проекты", "All projects")
        case "!open": return l.t("Открытые сейчас", "Open now")
        case "!gone": return l.t("Проекта больше нет", "Project folder gone")
        case let path?: return (path as NSString).lastPathComponent
        }
    }

    /// "14 сессий, 245 MB в ~/.claude/projects. Переписки хранятся 365 дней."
    private var footer: String {
        let claude = backend.state.sessions.filter { $0.kind == .claude }
        let n = claude.count
        let bytes = claude.reduce(0) { $0 + $1.size }
        let size = l.bytes(bytes)
        let days = backend.state.retentionDays ?? 30
        return l.t("\(l.count(n, "сессия", "сессии", "сессий", "session", "sessions")), \(size) в \(tilde(LoginEnvironment.claudeHome))/projects. Переписки хранятся \(l.count(days, "день", "дня", "дней", "day", "days")).",
                   "\(l.count(n, "сессия", "сессии", "сессий", "session", "sessions")), \(size) in \(tilde(LoginEnvironment.claudeHome))/projects. Transcripts are kept for \(days) days.")
    }

}

/// Превью сессии с действиями: продолжить, переименовать, перенести, сжать, удалить. Его показывают окно "Сессии"
/// и главное окно по клику на сессию в боковом меню.
struct SessionDetail: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let id: String
    /// Сессия открылась во вкладке главного окна.
    var onOpened: () -> Void = {}
    /// Сессию удалили.
    var onDeleted: () -> Void = {}
    @State private var preview: SessionPreview?
    /// Для какой сессии прочитано preview.
    @State private var previewFor: String?
    @State private var confirmDelete = false
    @State private var renaming = false
    /// Показана вся переписка, а не последние сообщения.
    @State private var full = false
    @State private var loadingFull = false

    var l: L { L(backend.state.lang) }

    /// Превью и id. Пока превью новой сессии не прочиталось, старое не показываем:
    /// продолжить, переименовать или удалить ушло бы не той сессии.
    private var shown: (preview: SessionPreview, id: String)? {
        guard let preview, preview.id != nil, previewFor == id else { return nil }
        return (preview, id)
    }

    var body: some View {
        Group {
            if case let (preview, id)? = shown {
                PreviewView(preview: preview, sessionId: id, size: backend.state.session(id: id)?.size,
                            onMoveToClaude: { moveToClaude(id) },
                            // папка сессии неизвестна: Codex открылся бы в домашней
                            onMoveToCodex: ClaudeTransfer.offered(id, state: backend.state) && preview.home?.isEmpty == false
                                ? { moveToCodex(id) } : nil,
                            onResume: { resume(awake: $0) }, onDelete: { confirmDelete = true },
                            onRename: { renaming = true }, onMove: move, onSlim: slim,
                            full: full, loadingFull: loadingFull, onReadAll: { readAll() })
            } else if previewFor == id {
                ContentUnavailableView(l.t("Переписку не прочитать", "Couldn't read the conversation"),
                                       systemImage: "exclamationmark.bubble",
                                       description: Text(preview?.error ?? ""))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: id) { await loadPreview() }
        .confirmationDialog(l.t("Удалить сессию?", "Delete the session?"), isPresented: $confirmDelete) {
            Button(l.t("Удалить", "Delete"), role: .destructive) { delete() }
        } message: {
            Text(l.t("Удалятся переписка, история правок и строки в history.jsonl. Вернуть нельзя.",
                     "The transcript, its file history and its lines in history.jsonl are removed. This can't be undone."))
        }
        .sheet(isPresented: $renaming) {
            if case let (preview, id)? = shown {
                RenameSessionSheet(id: id, current: preview.title ?? "") { Task { await loadPreview(); backend.refresh() } }
            }
        }
    }

    private func loadPreview() async {
        let id = self.id
        if previewFor != id {
            preview = nil
            previewFor = nil
            full = false
        }
        let result = await backend.read(id, all: full)
        // выбрали другую сессию, пока это превью читалось: оно уже не нужно
        guard !Task.isCancelled, self.id == id else { return }
        previewFor = id
        if result?.id == nil, let codex = backend.state.sessions.first(where: { $0.id == id && $0.kind == .codex }) {
            // тред не прочитался: превью без сообщений, продолжить его все равно можно
            preview = SessionPreview(id: id, title: codex.title, home: codex.cwd, total: nil, first: nil, last: nil,
                                     messages: [], error: result?.error, agent: "codex")
        } else {
            preview = result
        }
    }

    private func resume(awake: Bool) {
        guard case let (preview, id)? = shown else { return }
        let home = preview.home ?? ""
        let project = backend.state.project(containing: home)
        let path = project?.path ?? home
        let name = project?.name ?? (home as NSString).lastPathComponent
        let agent: LaunchSpec.Agent = preview.agent == "codex" ? .codex : .claude
        var spec = LaunchSpec.resume(id, cwd: home, project: project ?? AppState.Project(name: name, path: path), agent: agent,
                                     state: backend.state)
        spec.awake = awake
        workspace.launchFromAnotherWindow(spec, state: backend.state, ui: ui)
        onOpened()
    }

    /// Новая вкладка Claude Code в проекте треда Codex с его контекстом: /import-codex <id>.
    private func moveToClaude(_ id: String) {
        guard case let (preview, shownId)? = shown, shownId == id else { return }
        let home = preview.home ?? ""
        let project = backend.state.project(containing: home)
        let state = backend.state
        let destination = LaunchSpec(projectName: project?.name ?? (home as NSString).lastPathComponent,
                                     projectPath: project?.path ?? home, direct: state.routeDirect(.claude),
                                     subscription: state.defaultSubscription(.claude))
        let transfer: CodexTransfer = state.askRoute(.claude) ? .chooseRoute : .library
        guard let spec = transfer.confirmed(destination, sessionID: id, state: state),
              shown?.id == id else { return }
        workspace.launchFromAnotherWindow(spec, state: state, ui: ui)
        onOpened()
    }

    /// Новая вкладка Codex в проекте этой сессии с ее выжимкой.
    private func moveToCodex(_ id: String) {
        guard case let (preview, shownId)? = shown, shownId == id else { return }
        let home = preview.home ?? ""
        let project = backend.state.project(containing: home)
        let state = backend.state
        let destination = LaunchSpec(projectName: project?.name ?? (home as NSString).lastPathComponent,
                                     projectPath: project?.path ?? home, agent: .codex, direct: state.routeDirect(.codex),
                                     subscription: state.defaultSubscription(.codex))
        let transfer: ClaudeTransfer = state.askRoute(.codex) ? .chooseRoute : .library
        transfer.ask(destination, session: id, title: preview.title ?? l.untitled, state: state,
                     still: { shown?.id == id && ClaudeTransfer.offered(id, state: state) }) { spec in
            workspace.launchFromAnotherWindow(spec, state: state, ui: ui)
            onOpened()
        }
    }

    private func delete() {
        guard let id = shown?.id else { return }
        Task {
            if await backend.perform(["sessions", "rm", id, "-y"]) {
                preview = nil
                onDeleted()
            }
        }
    }

    /// Перенести в другую папку: agentmeister sessions mv переписывает cwd внутри сессии.
    private func move() {
        guard let id = shown?.id else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = l.t("Перенести", "Move")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            _ = await backend.perform(["sessions", "mv", id, url.path])
            await loadPreview()
        }
    }

    private func slim() {
        guard let id = shown?.id else { return }
        Task {
            _ = await backend.perform(["sessions", "slim", id, "-y"])
            await loadPreview()
        }
    }

    /// Вся переписка прямо в превью (app-state read --all) или снова последние сообщения.
    private func readAll() {
        guard !loadingFull else { return }
        full.toggle()
        loadingFull = true
        Task {
            await loadPreview()
            loadingFull = false
        }
    }
}

/// Строка списка: значок агента, название, чип "открыта", справа проект, время и размер; ниже совпадение.
struct LibraryRowView: View {
    @Environment(\.appLang) private var lang
    let row: LibraryRow
    let query: String
    let open: Bool

    var l: L { L(lang) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                AgentBadge(agent: row.agent, size: 18)
                Text(row.title.isEmpty ? l.untitled : row.title)
                    .fontWeight(.medium)
                    .lineLimit(1)
                if open {
                    Text(l.t("открыта", "open"))
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.teal)
                        .padding(.horizontal, 7)
                        .frame(height: 18)
                        .background(Capsule().fill(Ink.tealChip))
                }
                Spacer(minLength: 8)
                Text([row.project, row.time.map { l.agoLong($0) },
                      row.size.map { l.bytes($0) }]
                        .compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.faint)
                    .lineLimit(1)
            }
            if let hit = row.hits.first {
                Text(highlight(hit.snippet, query: query))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
                    .lineLimit(2)
                    .padding(.leading, 26)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Подсветить слова запроса. Поиск идет по основам слов, поэтому подсвечивается начало слова без окончания.
func highlight(_ text: String, query: String) -> AttributedString {
    var out = AttributedString(text)
    let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "_" })
    let lower = text.lowercased()
    for word in words where word.count >= 3 {
        let stem = String(word.prefix(max(3, word.count - 2)))
        var from = lower.startIndex
        while let range = lower.range(of: stem, range: from..<lower.endIndex) {
            if let start = AttributedString.Index(range.lowerBound, within: out),
               let end = AttributedString.Index(range.upperBound, within: out) {
                out[start..<end].foregroundColor = .primary
                out[start..<end].backgroundColor = Color.orange.opacity(0.28)
            }
            from = range.upperBound
        }
    }
    return out
}

struct PreviewView: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @ObservedObject private var liveSessions = LiveSessions.shared
    let preview: SessionPreview
    let sessionId: String
    let size: Int?
    let onMoveToClaude: () -> Void
    /// Nil: передать эту сессию в Codex нельзя.
    var onMoveToCodex: (() -> Void)?
    let onResume: (Bool) -> Void
    let onDelete: () -> Void
    let onRename: () -> Void
    let onMove: () -> Void
    let onSlim: () -> Void
    var full = false
    var loadingFull = false
    let onReadAll: () -> Void

    var l: L { L(backend.state.lang) }

    var body: some View {
        if preview.agent == "codex" { codexBody } else { claudeBody }
    }

    /// Тред Codex: переименовать, перенести, сжать и удалить умеют только команды для Claude Code, поэтому здесь
    /// продолжить, скопировать id и перенести контекст в Claude Code.
    private var codexBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if (preview.messages ?? []).isEmpty {
                Text(l.t("Переписку этого треда Codex прочитать не получилось. Продолжить его можно.",
                         "Couldn't read this Codex thread. You can still resume it."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Ink.card))
            } else {
                messages
            }
            HStack(spacing: 8) {
                PillButton(title: l.resume, prominent: true) { onResume(false) }
                    .keyboardShortcut(.defaultAction)
                PillButton(title: l.t("Продолжить, не давая Mac уснуть", "Resume and keep the Mac awake")) { onResume(true) }
            }
            FlowLayout(spacing: 6) {
                CapsuleButton(title: l.moveToClaude, action: onMoveToClaude)
                CapsuleButton(title: l.t("Скопировать id", "Copy id")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sessionId, forType: .string)
                }
            }
            Text(l.t("Перенос открывает новую вкладку Claude Code с /import-codex: Claude прочитает этот тред и продолжит задачу.",
                     "Moving opens a new Claude Code tab with /import-codex: Claude reads this thread and picks up the task."))
                .font(.system(size: 12))
                .foregroundStyle(Ink.muted)
                .lineLimit(3)
        }
        .padding(16)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            SectionCaption(text: preview.agent == "codex" ? l.t("Сессия Codex", "Codex session") : l.t("Сессия", "Session"))
            Text(preview.title ?? l.untitled)
                .font(.system(size: 17, weight: .semibold))
                .textSelection(.enabled)
            Text([String(sessionId.prefix(8)), tilde(preview.home ?? ""),
                  size.map { l.bytes($0) }]
                    .compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Ink.muted)
                .textSelection(.enabled)
        }
    }

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(preview.messages ?? []) { message in
                        MessageView(message: message, l: l)
                            .id(message.at)
                    }
                }
                .padding(12)
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Ink.card))
            .onAppear { if let last = preview.messages?.last { proxy.scrollTo(last.at, anchor: .bottom) } }
            // вся переписка подгрузилась или снова свернулась: остаемся на последнем сообщении
            .onChange(of: preview.messages?.count) { if let last = preview.messages?.last { proxy.scrollTo(last.at, anchor: .bottom) } }
        }
    }

    private var claudeBody: some View {
        // удалить, перенести или сжать сессию спящей вкладки нельзя: ей нечего было бы продолжать
        let live = liveSessions.list.contains { $0.sessionId == sessionId } || workspace.sleeping(session: sessionId) != nil
        return VStack(alignment: .leading, spacing: 12) {
            header
            messages
            HStack(spacing: 8) {
                PillButton(title: l.resume, prominent: true) { onResume(false) }
                    .keyboardShortcut(.defaultAction)
                PillButton(title: l.t("Продолжить, не давая Mac уснуть", "Resume and keep the Mac awake")) { onResume(true) }
            }
            FlowLayout(spacing: 6) {
                CapsuleButton(title: l.rename, action: onRename)
                CapsuleButton(title: l.t("Перенести в папку", "Move to folder"), action: onMove)
                    .disabled(live)
                CapsuleButton(title: l.slim, action: onSlim)
                    .disabled(live)
                if let onMoveToCodex {
                    CapsuleButton(title: l.moveToCodex, action: onMoveToCodex).help(l.moveToCodexHint)
                }
                CapsuleButton(title: l.t("Удалить", "Delete"), destructive: true, action: onDelete)
                    .disabled(live)
                CapsuleButton(title: l.t("Скопировать id", "Copy id")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(sessionId, forType: .string)
                }
            }
            if live {
                Text(l.t("Сессия сейчас открыта: перенести, сжать и удалить можно после того, как ее закроют.",
                         "The session is open now: move, slim and delete work once it is closed."))
                    .font(.system(size: 12)).foregroundStyle(Ink.amber).lineLimit(2)
            }
            Text(l.t("Перенос меняет папку сессии и ее cwd, переписка остается как была. Удаление убирает и историю правок, и строки в history.jsonl.",
                     "Moving changes the session folder and its cwd, the conversation stays as it was. Deleting also removes its file history and its lines in history.jsonl."))
                .font(.system(size: 12))
                .foregroundStyle(Ink.muted)
                .lineLimit(3)
            HStack(spacing: 8) {
                Button(full ? l.t("Только последние сообщения", "Only the latest messages")
                            : l.t("Читать переписку целиком", "Read the whole conversation"), action: onReadAll)
                    .buttonStyle(.textLink)
                    .disabled(loadingFull)
                if loadingFull { ProgressView().controlSize(.mini) }
            }
        }
        .padding(16)
    }
}

/// Переименовать сессию по id, как /rename. Для окна "Сессии", где вкладки может и не быть.
struct RenameSessionSheet: View {
    @EnvironmentObject var backend: Backend
    @Environment(\.dismiss) private var dismiss
    let id: String
    let current: String
    let done: () -> Void
    @State private var title = ""

    var l: L { L(backend.state.lang) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Переименовать сессию", "Rename the session")).font(.title3.weight(.semibold))
            TextField(l.t("Название", "Title"), text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                PillButton(title: l.rename, prominent: true, action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear { title = current }
    }

    private func save() {
        let clean = title.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        Task {
            _ = await backend.perform(["sessions", "rename", id, clean])
            done()
        }
        dismiss()
    }
}

/// Сообщение превью. Язык приходит значением: с Backend в окружении каждое сообщение перерисовывалось от смены
/// статуса любой сессии.
struct MessageView: View {
    let message: SessionPreview.Message
    let l: L

    var body: some View {
        let (who, color): (String, Color) = {
            switch message.role {
            case "user": return (l.t("ты", "you"), .accentColor)
            case "claude": return ("Claude", .orange)
            case "codex": return ("Codex", Ink.codexBadge)
            case "tool": return (l.t("команда", "command"), .secondary)
            case "error": return (l.t("ошибка", "error"), .red)
            default: return (message.role, .secondary)
            }
        }()
        VStack(alignment: .leading, spacing: 3) {
            Text(who)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
            if message.role == "tool" || message.role == "error" {
                Text(message.text)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(message.role == "tool" ? .secondary : .primary)
                    .textSelection(.enabled)
            } else {
                // ответы агентов и запросы приходят с разметкой Markdown
                MarkdownText(text: message.text, size: 12)
            }
        }
    }
}

/// Кнопка меню, которая открывает окно библиотеки. Commands не видят окружение, поэтому отдельный View.
struct OpenLibraryButton: View {
    @Environment(\.openWindow) private var openWindow
    let title: String

    var body: some View {
        Button(title) { openWindow(id: "library") }
            .shortcut(.library)
    }
}

/// Какие окна кроме главного были открыты. При следующем запуске они открываются снова, как и вкладки.
enum WindowMemory {
    static let key = "openWindows"

    static var open: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func set(_ id: String, open isOpen: Bool) {
        var ids = Set(open)
        if isOpen { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(Array(ids).sorted(), forKey: key)
    }
}

/// Открывает окна прошлого запуска. Висит в главном окне, потому что openWindow есть только у View.
struct ReopenWindows: ViewModifier {
    @Environment(\.openWindow) private var openWindow
    @State private var done = false

    func body(content: Content) -> some View {
        content.onAppear {
            guard !done else { return }
            done = true
            // окна статистики больше нет: она стала разделом настроек
            let ids = WindowMemory.open.filter { $0 != "usage" }
            DispatchQueue.main.async {
                for id in ids { openWindow(id: id) }
            }
        }
    }
}
