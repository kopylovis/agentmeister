import SwiftUI

/// Строка палитры: что показать, что сделать по Enter и по ⌘Enter ("в новой вкладке").
struct PaletteItem: Identifiable {
    enum Group: Int { case recent, sessions, thisSession, tools, app, projects, found }

    let id: String
    var group: Group
    let title: String
    let detail: String
    var shortcut = ""
    /// Попадает ли команда в "Недавние". Только то, что открывает окно, лист или новую сессию: ⌘K и ↩ по
    /// привычке не должны закрыть вкладку, перезапустить агента или переключить режим.
    var remember = false
    let run: @MainActor () -> Void
    /// ⌘Enter. Если nil, ⌘Enter делает то же, что Enter.
    var runInNewTab: (@MainActor () -> Void)?

    /// Насколько строка подходит под запрос, nil если не подходит. Подходить должно каждое слово запроса.
    func score(_ words: [String]) -> Int? {
        let title = PaletteSearch.Text(self.title), detail = PaletteSearch.Text(self.detail)
        var total = 0
        for word in words {
            guard let best = PaletteSearch.variants(word).compactMap({ PaletteSearch.score($0, title: title, detail: detail) }).max()
            else { return nil }
            total += best
        }
        return total
    }
}

/// Подбор строк палитры. Слово запроса ищется сначала в названии (начало, начало слова, середина, первые буквы
/// слов, буквы по порядку), потом в подписи. Запрос, набранный не в той раскладке, тоже находит.
enum PaletteSearch {
    struct Text {
        let whole: String
        let words: [Substring]
        /// Первые буквы слов: у "Git changes" это "gc".
        let initials: String

        init(_ text: String) {
            whole = text.lowercased()
            words = whole.split { !$0.isLetter && !$0.isNumber }
            initials = String(words.compactMap(\.first))
        }
    }

    static func score(_ word: String, title: Text, detail: Text) -> Int? {
        if title.whole.hasPrefix(word) { return 100 }
        if title.words.contains(where: { $0.hasPrefix(word) }) { return 80 }
        if title.whole.contains(word) { return 60 }
        if word.count >= 2 && subsequence(word, of: title.initials) { return 50 }
        if detail.words.contains(where: { $0.hasPrefix(word) }) { return 40 }
        if detail.whole.contains(word) { return 30 }
        if word.count >= 3 && fuzzy(word, in: title) { return 10 }
        return nil
    }

    /// Буквы слова идут в строке по порядку, может быть с пропусками.
    static func subsequence(_ word: String, of text: String) -> Bool {
        var rest = Substring(text)
        for char in word {
            guard let i = rest.firstIndex(of: char) else { return false }
            rest = rest[rest.index(after: i)...]
        }
        return true
    }

    /// Буквы слова идут в строке по порядку, начиная с начала какого-то слова и на отрезке не длиннее трех длин
    /// запроса: "sesslib" находит "Session library", а "plan" не находит "Snapshot tests for the launch list".
    static func fuzzy(_ word: String, in text: Text) -> Bool {
        let chars = Array(text.whole), query = Array(word)
        guard let first = query.first else { return false }
        for start in chars.indices where chars[start] == first && (start == 0 || !(chars[start - 1].isLetter || chars[start - 1].isNumber)) {
            var i = start, matched = 0
            while i < chars.count && matched < query.count && i - start < query.count * 3 {
                if chars[i] == query[matched] { matched += 1 }
                i += 1
            }
            if matched == query.count { return true }
        }
        return false
    }

    /// Слово как набрано и то же слово в другой раскладке: "yfcnhjqrb" ищет и "настройки", "ыуеештпы" и "settings".
    static func variants(_ word: String) -> [String] {
        let swapped = String(word.map { layout[$0] ?? $0 })
        return swapped == word ? [word] : [word, swapped]
    }

    private static let layout: [Character: Character] = {
        let en = Array("qwertyuiop[]asdfghjkl;'zxcvbnm,.`")
        let ru = Array("йцукенгшщзхъфывапролджэячсмитьбюё")
        var map: [Character: Character] = [:]
        for (a, b) in zip(en, ru) { map[a] = b; map[b] = a }
        return map
    }()

    /// Запрос словами, в нижнем регистре.
    static func words(_ query: String) -> [String] {
        query.lowercased().split(separator: " ").map(String.init)
    }
}

/// Что запускали из палитры последним, сначала самое свежее. Только команды с remember.
enum PaletteRecent {
    private static let key = "palette.recent"

    static var ids: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func note(_ id: String) {
        UserDefaults.standard.set(Array(([id] + ids.filter { $0 != id }).prefix(12)), forKey: key)
    }
}

/// Палитра команд по ⌘K, как в макете Palette.dc.html: сессии (открытые вкладки и недавние), действия этой
/// сессии и инструменты agentmeister.
struct PaletteView: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @ObservedObject private var keys = ShortcutStore.shared
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var query = ""
    @State private var cursor = 0
    /// Сессии, где запрос нашелся в переписке, и запрос, для которого они найдены.
    @State private var found: [SearchResults.Result] = []
    @State private var foundFor = ""
    @State private var searching = false

    var l: L { L(backend.state.lang) }

    /// Вкладка Claude Code, в которую палитра вписывает команды вроде /ask: текущая, а на экране проекта вкладка этого
    /// проекта.
    private var claudeTab: TerminalTab? {
        if let path = ui.projectScreen {
            return workspace.tabs.first { $0.spec.projectPath == path && $0.spec.agent == .claude && $0.spec.utility == nil && $0.running }
        }
        guard let tab = workspace.current, tab.spec.utility == nil, tab.spec.agent == .claude, tab.running else { return nil }
        return tab
    }

    /// Новая вкладка Claude в проекте текущей вкладки или открытого экрана проекта с этим первым запросом.
    private func openWithPrompt(_ prompt: String) {
        if let path = ui.projectScreen {
            let name = backend.state.projects.first { $0.path == path }?.name ?? (path as NSString).lastPathComponent
            var spec = LaunchSpec(projectName: name, projectPath: path)
            spec.applyDefaultRoute(backend.state)
            spec.firstPrompt = prompt
            workspace.launch(spec, state: backend.state, ui: ui)
            ui.projectScreen = nil
            return
        }
        guard let spec = workspace.current?.spec, spec.utility == nil else { return }
        var fresh = LaunchSpec(projectName: spec.projectName, projectPath: spec.projectPath, direct: spec.direct,
                               subscription: spec.subscription)
        fresh.firstPrompt = prompt
        workspace.open(fresh)
    }

    /// Лист главного окна открывается, когда палитра (тоже лист) уже закрылась.
    private func afterClose(_ action: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { action() }
    }

    /// Инструмент-команда Claude Code: Enter вписывает ее в текущую вкладку, ⌘Enter открывает с ней новую.
    private func slash(_ id: String, _ title: String, _ detail: String, _ command: String, key: String = "",
                       remember: Bool = true) -> PaletteItem {
        PaletteItem(id: id, group: .tools, title: title, detail: detail, shortcut: key, remember: remember, run: {
            guard let tab = claudeTab else { return openWithPrompt(command) }
            if ui.projectScreen != nil {
                workspace.selected = tab.id
                ui.projectScreen = nil
            }
            tab.type(command)
        }, runInNewTab: { openWithPrompt(command) })
    }

    private var items: [PaletteItem] {
        var out: [PaletteItem] = []
        // ⌘1–⌘9 считают вкладки ленты, подзадачи в ней не стоят
        let strip = workspace.roots.map(\.id)
        for tab in workspace.tabs {
            let place = strip.firstIndex(of: tab.id) ?? 9
            let saved = backend.state.session(id: tab.sessionId)
            out.append(PaletteItem(id: "tab-\(tab.id)", group: .sessions,
                                   title: saved?.title.isEmpty == false ? saved!.title : tab.title,
                                   detail: tab.spec.projectName + " · " + l.t("открыта", "open"),
                                   shortcut: place < 9 ? "⌘\(place + 1)" : "") {
                // onChange(of: selected) не сработает, если вкладка уже выбрана, а экран проекта должен закрыться
                ui.projectScreen = nil
                workspace.selected = tab.id
            })
        }
        let open = Set(workspace.tabs.compactMap(\.sessionId))
        for session in backend.state.sessions where !open.contains(session.id) {
            let project = backend.state.project(containing: session.cwd)
            guard let project else { continue }
            out.append(PaletteItem(id: "s-\(session.id)", group: .sessions,
                                   title: session.title.isEmpty ? l.untitled : session.title,
                                   detail: (session.kind == .codex ? "Codex · " : "") + project.name + " · "
                                       + (workspace.liveElsewhere.contains(session.id)
                                       ? l.t("открыта в другом окне", "open in another window") : l.agoLong(session.mtime))) {
                workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state, ui: ui)
            })
        }

        let tab = workspace.current
        let claude = tab != nil && tab?.spec.utility == nil && tab?.spec.agent == .claude
        out.append(PaletteItem(id: "a-new", group: .thisSession, title: l.newSession, detail: "", shortcut: keys.label(.newSession), remember: true) {
            ui.newSessionProject = workspace.current?.spec.projectPath
            ui.showNewSession = true
        })
        if let tab {
            out.append(PaletteItem(id: "a-restart", group: .thisSession,
                                   title: claude && TerminalTab.restartUpdates ? l.t("Перезапустить с обновлением", "Restart with update") : l.restart,
                                   detail: claude && TerminalTab.restartUpdates ? "agent-update" : "", shortcut: keys.label(.restart)) {
                tab.askRestart()
            })
            if claude && tab.sessionId != nil {
                out.append(PaletteItem(id: "a-slim", group: .thisSession, title: l.slim,
                                       detail: l.t("убрать старые скриншоты и длинные выводы", "drop old screenshots and long outputs")) {
                    tab.askSlim()
                })
            }
            if tab.spec.utility == nil {
                out.append(PaletteItem(id: "a-fresh", group: .thisSession, title: l.t("С чистого листа", "Fresh start"),
                                       detail: l.t("эта сессия останется в списке", "this one stays in the list")) {
                    tab.askFresh()
                })
            }
            if claude {
                out.append(PaletteItem(id: "a-forget", group: .thisSession, title: l.forget,
                                       detail: l.t("удалить без следа и открыть чистую", "delete without a trace and open a clean one")) {
                    ui.forgetting = tab
                })
            }
        }
        if let waiting = workspace.nextWaiting() {
            out.append(PaletteItem(id: "a-waiting", group: .thisSession, title: l.t("К вкладке, которая ждет", "Jump to the waiting tab"),
                                   detail: waiting.title, shortcut: keys.label(.waitingTab)) {
                workspace.attend(waiting, ui: ui)
            })
        }
        if let tab {
            if tab.spec.utility == nil {
                out.append(PaletteItem(id: "a-changes", group: .thisSession, title: l.t("Изменения git", "Git changes"),
                                       detail: l.t("все диффы репозитория в отдельном окне", "every diff of the repository in a window"), remember: true) {
                    let dir = tab.spec.projectPath
                    Task {
                        let root = await Task.detached { GitChanges.snapshot(at: dir)?.root }.value
                        if let root { openWindow(id: "changes", value: root) }
                    }
                })
            }
            out.append(PaletteItem(id: "a-close", group: .thisSession, title: l.closeTab, detail: tab.title,
                                   shortcut: keys.label(.closeTab)) {
                workspace.closeAsking(tab.id)
            })
        }
        if !workspace.previousTabs.isEmpty {
            out.append(PaletteItem(id: "a-previous-tabs", group: .tools, title: l.t("Вернуть прошлые вкладки", "Reopen previous tabs"),
                                   detail: PreviousTabsRow.count(workspace.previousTabs.count, l)) {
                ui.projectScreen = nil
                workspace.reopenPrevious()
            })
        }
        out.append(PaletteItem(id: "a-parallel", group: .thisSession, title: l.t("Параллельная задача", "Parallel task"),
                               detail: l.t("своя ветка и worktree", "own branch and worktree"), shortcut: keys.label(.parallel), remember: true) {
            ui.newSessionProject = ui.projectScreen ?? workspace.current?.spec.projectPath
            ui.showParallel = true
        })

        out.append(slash("t-ask", l.t("Спросить другой проект", "Ask another project"),
                         l.t("отдельный Claude только на чтение", "a separate read-only Claude"), "/ask ", key: keys.label(.ask)))
        out.append(slash("t-shot", l.t("Снимок окна", "Window screenshot"), "Simulator, Chrome, …", "/shot ", key: keys.label(.shot)))
        out.append(slash("t-release", l.t("Заметки к релизу", "Release notes"),
                         l.t("\"Что нового\" для fastlane", "\"What's new\" for fastlane"), "/release-notes"))
        // только открывает лист: саму команду вне песочницы запускает клик в нем, а не Enter по привычке
        if let path = ui.projectScreen ?? workspace.current?.spec.projectPath {
            for command in backend.state.hostCommands(in: path) {
                out.append(PaletteItem(id: "h-\(command.name)", group: .tools, title: command.name,
                                       detail: "host-run · " + l.t("запуск и вывод", "run and output") + " · " + command.line) {
                    afterClose { ui.hostRunOutput = HostRunTarget(name: command.name) }
                })
            }
        }
        out.append(PaletteItem(id: "t-usage", group: .tools, title: l.t("Статистика", "Usage"),
                               detail: l.t("расход, токены и время", "spending, tokens and time"), shortcut: keys.label(.usage), remember: true) {
            UsageOpener.open(openSettings)
        })

        out.append(PaletteItem(id: "w-library", group: .app, title: l.t("Сессии", "Session library"),
                               detail: l.t("все сессии, поиск по переписке", "every session, search in conversations"),
                               shortcut: keys.label(.library), remember: true) {
            openWindow(id: "library")
        })
        out.append(PaletteItem(id: "w-browser", group: .app, title: l.t("Браузер через proxy", "Proxy browser"),
                               detail: l.t("окно WebKit или профиль Chrome", "a WebKit window or a Chrome profile"),
                               shortcut: keys.label(.browser), remember: true) {
            afterClose { ui.showBrowser = true }
        })
        if ClaudeDesktop.app != nil && backend.state.proxy?.configured == true {
            out.append(PaletteItem(id: "w-claude-desktop", group: .app, title: l.t("Claude Desktop через proxy", "Claude Desktop through the proxy"),
                                   detail: l.t("с поясом и языком страны выхода", "with the exit country's time zone and language"), remember: true) {
                let state = backend.state
                afterClose { ClaudeDesktop.open(state) }
            })
        }
        out.append(PaletteItem(id: "w-inspector", group: .app, title: l.inspector,
                               detail: ui.showInspector ? l.t("скрыть", "hide") : l.t("показать", "show"),
                               shortcut: keys.label(.inspector)) {
            ui.showInspector.toggle()
        })
        out.append(PaletteItem(id: "w-sidebar", group: .app, title: l.t("Свернуть или развернуть проекты", "Collapse or expand projects"),
                               detail: "", shortcut: keys.label(.sidebar)) {
            ui.sidebarCollapsed.toggle()
        })
        for key in SidebarFooter.order where backend.state.modes[key] != nil {
            let on = backend.state.modes[key] == true
            out.append(PaletteItem(id: "m-\(key)", group: .app, title: l.modeTitle(key),
                                   detail: key + " · " + (on ? l.t("включен, ↩ выключит", "on, ↩ turns it off")
                                                              : l.t("выключен, ↩ включит", "off, ↩ turns it on"))) {
                backend.setMode(key, on: !on)
            })
        }
        // статистика уже есть выше, в инструментах, с горячей клавишей
        for section in SettingsSection.allCases where section != .usage {
            out.append(PaletteItem(id: "o-\(section.rawValue)", group: .app, title: section.title(l),
                                   detail: l.t("настройки", "settings"), remember: true) {
                UserDefaults.standard.set(section.rawValue, forKey: "settingsSection")
                openSettings()
                NSApp.activate()
            })
        }
        for hit in SettingsIndex.all {
            out.append(PaletteItem(id: "o-" + hit.id, group: .app, title: hit.title(l),
                                   detail: l.t("настройки", "settings") + " · " + hit.section.title(l) + (hit.words.isEmpty ? "" : " · " + hit.words)) {
                hit.aim(l)
                openSettings()
                NSApp.activate()
            })
        }

        let quick = RouteTarget(backend.state.preferredAgent)
        let quickRoute = backend.state.askRoute(quick) ? l.t("маршрут спросит", "asks for the route")
            : backend.state.routeDirect(quick) ? l.t("напрямую", "direct")
            : l.t("через proxy", "via proxy") + (backend.state.defaultSubscription(quick).map { " " + $0 } ?? "")
        for project in backend.state.projects {
            out.append(PaletteItem(id: "p-\(project.path)", group: .projects,
                                   title: l.t("Новая сессия в ", "New session in ") + project.name,
                                   detail: quickRoute, remember: true) {
                workspace.launch(LaunchSpec.quick(project, state: backend.state), state: backend.state, ui: ui)
            })
        }
        return out
    }

    private var filtered: [PaletteItem] {
        let words = PaletteSearch.words(query)
        let all = items
        let recent = PaletteRecent.ids
        if !words.isEmpty {
            let ranked = Self.ranked(all, words: words, recent: recent)
            return ranked + foundItems(skipping: Set(ranked.map(\.id)))
        }
        // без запроса проекты, окна, режимы и настройки не нужны, а недавних сессий хватит пяти: остальные
        // находятся по словам. Три последние команды идут отдельной группой наверху, ↩ сразу после ⌘K повторяет
        // последнюю
        let used = recent.compactMap { id in all.first { $0.id == id && $0.remember } }.prefix(3).map { item -> PaletteItem in
            var copy = item
            copy.group = .recent
            return copy
        }
        let usedIds = Set(used.map(\.id))
        var sessions = 0, commands = 0
        let rest = all.filter { item in
            if usedIds.contains(item.id) || item.group == .projects || item.group == .app { return false }
            if item.id.hasPrefix("s-") { sessions += 1; return sessions <= 5 }
            if item.id.hasPrefix("h-") { commands += 1; return commands <= 3 }
            return true
        }
        return used + rest
    }

    /// Сессии, где запрос нашелся в тексте переписки, а не в названии: группа в конце выдачи. Сессия, которая
    /// уже есть в выдаче по названию, второй раз не показывается.
    private func foundItems(skipping shown: Set<String>) -> [PaletteItem] {
        guard foundFor == query.trimmingCharacters(in: .whitespaces) else { return [] }
        var out: [PaletteItem] = []
        for result in found {
            let tab = workspace.tabs.first { $0.sessionId == result.id }
            if shown.contains("s-\(result.id)") || tab.map({ shown.contains("tab-\($0.id)") }) == true { continue }
            let session = backend.state.session(id: result.id)
            let project = session.flatMap { backend.state.project(containing: $0.cwd) }
            guard tab != nil || project != nil else { continue }
            let snippet = result.hits.first?.snippet.split(whereSeparator: \.isNewline).joined(separator: " ")
                .trimmingCharacters(in: .whitespaces) ?? ""
            out.append(PaletteItem(id: "f-\(result.id)", group: .found,
                                   title: result.title.isEmpty ? l.untitled : result.title,
                                   detail: [snippet, (result.home as NSString).lastPathComponent].filter { !$0.isEmpty }.joined(separator: " · ")) {
                if let tab {
                    ui.projectScreen = nil
                    workspace.selected = tab.id
                } else if let session, let project {
                    workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state, ui: ui)
                }
            })
            if out.count == 8 { break }
        }
        return out
    }

    /// Выдача по запросу: группы по лучшему совпадению в них, внутри группы лучшие выше. Недавно запущенная
    /// команда получает прибавку, при равенстве остается прежний порядок.
    static func ranked(_ items: [PaletteItem], words: [String], recent: [String]) -> [PaletteItem] {
        var scored: [(item: PaletteItem, score: Int, index: Int)] = []
        for (index, item) in items.enumerated() {
            guard var score = item.score(words) else { continue }
            if item.remember, let r = recent.firstIndex(of: item.id) { score += max(0, 24 - 2 * r) }
            scored.append((item, score, index))
        }
        var best: [PaletteItem.Group: Int] = [:]
        for entry in scored { best[entry.item.group] = max(best[entry.item.group] ?? .min, entry.score) }
        scored.sort { a, b in
            if a.item.group != b.item.group {
                let ga = best[a.item.group]!, gb = best[b.item.group]!
                return ga != gb ? ga > gb : a.item.group.rawValue < b.item.group.rawValue
            }
            return a.score != b.score ? a.score > b.score : a.index < b.index
        }
        return scored.map(\.item)
    }

    var body: some View {
        PaletteShell(query: $query, cursor: $cursor, list: filtered, searching: searching, newTab: true,
                     prompt: l.t("Сессия, действие или инструмент", "Session, action or tool"), l: l)
        // поиск по тексту переписки: agentmeister app-state search, когда в запросе от трех букв и набор затих
        .task(id: query) {
            let q = query.trimmingCharacters(in: .whitespaces)
            guard q.count >= 3 else { found = []; foundFor = ""; searching = false; return }
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            searching = true
            let result = await backend.search(q)
            guard !Task.isCancelled else { return }
            found = result?.results ?? []
            foundFor = q
            searching = false
        }
        .onAppear {
            // демо: запрос из аргумента -demo.paletteQuery, чтобы снять выдачу палитры
            if Demo.active, let q = UserDefaults.standard.string(forKey: "demo.paletteQuery") { query = q }
        }
    }
}

/// Окно палитры: поле запроса, строки по группам и клавиши. Что в строках, решает тот, кто ее открыл: этот Mac или другой.
struct PaletteShell: View {
    @Binding var query: String
    @Binding var cursor: Int
    let list: [PaletteItem]
    let searching: Bool
    /// ⌘↩ открывает в новой вкладке: подсказка внизу.
    let newTab: Bool
    let prompt: String
    let l: L
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    private func groupTitle(_ g: PaletteItem.Group) -> String {
        switch g {
        case .sessions: return l.t("Сессии", "Sessions")
        case .recent: return l.t("Недавние", "Recent")
        case .thisSession: return l.t("Эта сессия", "This session")
        case .tools: return l.t("Инструменты", "Tools")
        case .app: return l.t("Приложение", "App")
        case .found: return l.t("В переписке", "In conversations")
        case .projects: return l.projects
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(Ink.muted)
                TextField(prompt, text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($focused)
                    .onSubmit { run(newTab: false) }
                    .onKeyPress(.downArrow) { cursor = min(cursor + 1, max(0, list.count - 1)); return .handled }
                    .onKeyPress(.upArrow) { cursor = max(cursor - 1, 0); return .handled }
                    .onKeyPress(.return, phases: .down) { press in
                        guard press.modifiers.contains(.command) else { return .ignored }
                        run(newTab: true)
                        return .handled
                    }
                    .accessibilityLabel(l.t("Палитра команд", "Command palette"))
                if searching {
                    ProgressView().controlSize(.small)
                } else {
                    Text("esc").font(.system(size: 11)).foregroundStyle(Ink.faint)
                }
            }
            .padding(.horizontal, 20)
            .frame(height: 56)
            Rectangle().fill(Ink.hairline).frame(height: 1)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { index, item in
                            if index == 0 || list[index - 1].group != item.group {
                                SectionCaption(text: groupTitle(item.group))
                                    .padding(.horizontal, 12)
                                    .padding(.top, 8)
                                    .padding(.bottom, 4)
                            }
                            PaletteRow(item: item, selected: index == cursor)
                                .id(item.id)
                                .onTapGesture { cursor = index; run(newTab: false) }
                        }
                        if list.isEmpty {
                            Text(l.t("Ничего не нашлось", "Nothing found"))
                                .foregroundStyle(Ink.muted)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        }
                    }
                    .padding(8)
                }
                .onChange(of: cursor) {
                    if cursor < list.count { proxy.scrollTo(list[cursor].id, anchor: .center) }
                }
            }
            Rectangle().fill(Ink.hairline).frame(height: 1)
            HStack(spacing: 16) {
                Text("↑↓ " + l.t("выбрать", "select"))
                Text("↩ " + l.t("выполнить", "run"))
                if newTab { Text("⌘↩ " + l.t("в новой вкладке", "in a new tab")) }
                Spacer()
            }
            .font(.system(size: 11))
            .foregroundStyle(Ink.faint)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
        .frame(width: 600, height: 520)
        .background(OutsideClickMonitor { dismiss() })
        .onChange(of: query) { cursor = 0 }
        .onAppear { focused = true }
    }

    private func run(newTab: Bool) {
        guard cursor < list.count else { return }
        let item = list[cursor]
        if item.remember { PaletteRecent.note(item.id) }
        dismiss()
        DispatchQueue.main.async { (newTab ? item.runInNewTab ?? item.run : item.run)() }
    }
}

struct PaletteRow: View {
    let item: PaletteItem
    let selected: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title)
                    .fontWeight(.medium)
                    .foregroundStyle(selected ? Ink.strong : Ink.text)
                    .lineLimit(1)
                if !item.detail.isEmpty {
                    Text(item.detail).font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1)
                }
            }
            Spacer()
            Text(item.shortcut)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Ink.faint)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 40)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(selected ? Ink.hover : .clear))
        .contentShape(Rectangle())
    }
}
