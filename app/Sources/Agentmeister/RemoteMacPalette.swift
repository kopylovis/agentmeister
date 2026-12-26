import SwiftUI

/// Палитра ⌘K, пока окно управляет другим Mac: его вкладки, проекты и команды агента. Действий этого Mac в ней нет.
struct RemoteMacPalette: View {
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared
    let l: L
    @State private var query = ""
    @State private var cursor = 0
    @State private var projects: [RemoteProject] = []
    @State private var commands: [RemoteCommand] = []

    var body: some View {
        PaletteShell(query: $query, cursor: $cursor, list: list, searching: false, newTab: false,
                     prompt: l.t("Вкладка, проект или команда на \(session.mac.name)", "Tab, project or command on \(session.mac.name)"), l: l)
            .task { if let found = try? await session.projects() { projects = found.projects } }
            .task {
                guard let tab = mode.tab, !tab.readOnly else { return }
                commands = (try? await session.commands(tab.id)) ?? []
            }
            .onAppear {
                if Demo.active, let q = UserDefaults.standard.string(forKey: "demo.paletteQuery") { query = q }
            }
    }

    /// Последней всегда идет строка поиска по перепискам с тем, что набрано.
    private var list: [PaletteItem] {
        let text = query.trimmingCharacters(in: .whitespaces), found = Self.filter(items, query)
        guard session.hello.canSearch, text.count >= 2 else { return found }
        return found + [PaletteItem(id: "search", group: .found, title: l.t("Искать «\(text)» в переписках", "Search conversations for \"\(text)\""), detail: session.mac.name) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { mode.askSearch(text) }
        }]
    }

    /// Без запроса хватит вкладок и действий: команд у агента до трех сотен.
    static func filter(_ items: [PaletteItem], _ query: String) -> [PaletteItem] {
        let words = PaletteSearch.words(query)
        if words.isEmpty { return items.filter { $0.group != .thisSession && $0.group != .projects } }
        return PaletteView.ranked(items, words: words, recent: [])
    }

    private var items: [PaletteItem] {
        let label = ShortcutStore.shared.label
        var out: [PaletteItem] = []
        for (i, tab) in session.shownTabs.enumerated() {
            let waiting = tab.status == "waiting" ? " · " + l.t("ждет ответа", "waiting for you")
                : RemoteMenuSessions.status(tab) == "failed" ? " · " + l.t("ход оборвался", "turn cut off") : ""
            out.append(PaletteItem(id: "tab-" + tab.id, group: .sessions, title: tab.title.isEmpty ? l.untitled : tab.title,
                                   detail: tab.project + waiting, shortcut: i < 9 ? "⌘\(i + 1)" : "") { mode.select(tab.id) })
        }
        if let tab = mode.tab, !tab.readOnly {
            for c in commands {
                // команда работает только в начале запроса, поэтому встает перед набранным
                out.append(PaletteItem(id: "cmd-" + c.name, group: .thisSession, title: "/" + c.name, detail: c.description) {
                    mode.insert("/" + c.name + " ", into: tab.id, first: true, separator: "")
                })
            }
        }
        func tool(_ id: String, _ title: String, _ detail: String, _ key: String = "", sheet: Bool = false, _ run: @escaping @MainActor () -> Void) {
            out.append(PaletteItem(id: id, group: .tools, title: title, detail: detail, shortcut: key, run: {
                // лист открывается, когда палитра (тоже лист) уже закрылась
                if sheet { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { run() } } else { run() }
            }))
        }
        let canManage = session.hello.canManage
        if canManage { tool("new", l.newSession, session.mac.name, label(.newSession), sheet: true) { mode.askNewSession() } }
        if session.hello.canParallel {
            tool("parallel", l.t("Параллельная задача", "Parallel task"), l.t("в своей ветке и worktree", "in its own branch and worktree"),
                 label(.parallel), sheet: true) { mode.askParallel() }
        }
        if session.hello.canSearch {
            tool("conversations", l.t("Найти в переписках", "Search conversations"), session.mac.name, sheet: true) { mode.askSearch() }
        }
        if canManage { tool("browser", l.t("Браузер через proxy", "Proxy browser"), session.mac.name, label(.browser), sheet: true) { mode.askBrowser() } }
        if session.tabs.contains(where: { ["waiting", "failed"].contains(RemoteMenuSessions.status($0)) }) {
            tool("waiting", l.t("К вкладке, которая ждет тебя", "Go to the tab waiting for you"), "", label(.waitingTab)) { mode.selectWaiting() }
        }
        if mode.canFind { tool("find", l.t("Найти в выводе", "Find in output"), l.t("вместе с историей", "with history"), "⌘F", sheet: true) { mode.feed?.find.find(.showFindInterface) } }
        if !session.shownNotes.isEmpty {
            tool("notes", l.t("Заметки Claude Code", "Claude Code notes"), "Heads up, You should know", sheet: true) { mode.showNotes = true }
        }
        if canManage, let tab = mode.tab, !tab.readOnly {
            tool("close", l.closeTab, tab.title, label(.closeTab), sheet: true) { mode.closing = tab }
        }
        if session.hello.canResumeTab, let tab = mode.tab, !tab.readOnly, tab.status == "exited", tab.starting == nil {
            tool("resume", l.t("Продолжить сессию", "Resume the session"), tab.title) { mode.perform { try await $0.resume(tab.id) } }
        }
        if canManage, let tab = mode.tab, !tab.readOnly, tab.status != "exited" {
            tool("awake", tab.awake ? l.t("Разрешить сон", "Let it sleep") : l.t("Не спать", "Stay awake"), tab.title) {
                mode.perform { try await $0.set(tab.id, awake: !tab.awake) }
            }
            if tab.canStrict {
                tool("strict", tab.strict ? l.t("Снять строгий режим", "Turn strict mode off") : l.t("Строгий режим", "Strict mode"),
                     l.t("перезапуск той же сессии", "restarts the same session")) { RemoteTabToggles.askStrict(tab, l) }
            }
        }
        if session.hello.canRestart {
            tool("restart", l.t("Перезапустить Agentmeister", "Restart Agentmeister"), session.mac.name, sheet: true) { mode.confirmingRestart = true }
        }
        tool("leave", l.t("Вернуться на этот Mac", "Back to this Mac"), "") { mode.leave() }
        for mac in mode.macs where mac.id != session.mac.id {
            tool("mac-" + mac.id, l.t("Управлять \(mac.name)", "Control \(mac.name)"), "") { mode.enter(mac) }
        }
        if session.hello.canReview {
            if let tab = mode.tab {
                tool("changes", l.t("Изменения", "Changes"), tab.project) { mode.review = .tab(tab.id) }
            }
            for p in projects {
                out.append(PaletteItem(id: "r-" + p.id, group: .projects, title: p.name, detail: l.t("изменения, задачи, коммиты", "changes, tasks, commits")) {
                    mode.review = .project(p.id)
                })
            }
        }
        for p in projects where canManage {
            out.append(PaletteItem(id: "p-" + p.id, group: .projects, title: p.name, detail: l.t("новая сессия", "new session")) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { mode.askNewSession(project: p.id) }
            })
        }
        return out
    }
}
