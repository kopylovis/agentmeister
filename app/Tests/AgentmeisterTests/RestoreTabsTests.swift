import AppKit
import Foundation
import Testing
@testable import Agentmeister

@MainActor struct RestoreTabsTests {
    private func roundTrip(_ spec: LaunchSpec, sid: String?) throws -> Workspace.SavedTab {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "/tabs.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        Workspace.SavedTab.write([Workspace.SavedTab(spec, sessionId: sid, selected: true, id: nil)], to: url)
        return try #require(Workspace.SavedTab.read(url).first)
    }

    @Test func terminalComesBackAsACleanShellOnTheSameRoute() throws {
        let saved = try roundTrip(.terminal(name: "p", path: "/tmp/p", direct: false, subscription: "main"), sid: nil)
        let spec = saved.spec(resume: nil, routes: SessionRoutes(url: nil))
        #expect(spec.terminal && spec.projectPath == "/tmp/p" && spec.proxied && spec.subscription == "main" && spec.resumeId == nil)
        let direct = try roundTrip(.terminal(name: "p", path: "/tmp/p", direct: true), sid: nil)
            .spec(resume: nil, routes: SessionRoutes(url: nil))
        #expect(direct.terminal && !direct.proxied && direct.bare)
    }

    @Test func agentTabKeepsItsSettings() throws {
        var spec = LaunchSpec(projectName: "p", projectPath: "/tmp/p", agent: .claude, direct: false, subscription: "work")
        spec.awake = true
        spec.strict = true
        spec.remoteControl = true
        let back = try roundTrip(spec, sid: "a").spec(resume: "a", routes: SessionRoutes(url: nil))
        #expect(!back.terminal && back.awake && back.strict && back.remoteControl && back.subscription == "work" && back.resumeId == "a")
    }

    @Test func routeInTabsFileCannotMakeAProxiedSessionDirect() throws {
        let routes = SessionRoutes(url: nil)
        var proxied = LaunchSpec(projectName: "p", projectPath: "/tmp/p", direct: false, subscription: "main")
        proxied.strict = true
        routes.remember([("a", proxied)])
        let forged = try roundTrip(LaunchSpec(projectName: "p", projectPath: "/tmp/p", direct: true), sid: "a")
        let spec = forged.spec(resume: "a", routes: routes)
        #expect(!spec.direct && spec.subscription == "main" && spec.strict)
    }

    /// Окно со своей папкой вкладок. saved и previous лежат в ней до запуска.
    private func withWorkspace(saved: [Workspace.SavedTab] = [], previous: [Workspace.SavedTab] = [], old: URL? = nil,
                               routes: SessionRoutes? = nil,
                               _ body: (Workspace, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        if old == nil { Workspace.SavedTab.write(saved, to: folder.appendingPathComponent("tabs.json")) }
        if !previous.isEmpty { Workspace.SavedTab.write(previous, to: folder.appendingPathComponent("tabs-previous.json")) }
        // лист с вопросом после сбоя тесту не нужен, а ключ общий с приложением
        let clean = UserDefaults.standard.object(forKey: Workspace.cleanExitKey)
        UserDefaults.standard.set(true, forKey: Workspace.cleanExitKey)
        defer { UserDefaults.standard.set(clean, forKey: Workspace.cleanExitKey) }
        let workspace = Workspace(files: TabFiles(folder: folder, old: old), routes: routes ?? SessionRoutes(url: nil))
        defer { workspace.tabs.forEach { $0.terminate() } }
        try await body(workspace, folder)
    }

    private func tab(_ path: String, sid: String? = nil, selected: Bool = false) -> Workspace.SavedTab {
        Workspace.SavedTab(LaunchSpec(projectName: "p", projectPath: path), sessionId: sid, selected: selected, id: UUID())
    }

    /// «Вернуть» без диска: вкладка с него пропадала совсем.
    @Test func reopeningThePreviousSetKeepsTabsOfAnUnpluggedDisk() async throws {
        let away = tab("/Volumes/agentmeister-no-such-disk/app", selected: true), deleted = tab("/tmp/agentmeister-no-such-folder")
        try await withWorkspace(previous: [away, tab("/tmp"), deleted]) { workspace, folder in
            workspace.restore(live: [], state: AppState())
            #expect(workspace.previousTabs.count == 3 && workspace.tabs.isEmpty)
            workspace.reopenPrevious()
            #expect(workspace.tabs.map(\.spec.projectPath) == ["/tmp"] && workspace.previousTabs.isEmpty)
            let kept = Workspace.SavedTab.read(folder.appendingPathComponent("tabs.json"))
            #expect(kept.map(\.projectPath) == [away.projectPath, "/tmp"] && kept[0].id == away.id && !kept[0].selected)
        }
    }

    private func session(_ sid: String, subscription: String? = nil) -> LaunchSpec {
        var spec = LaunchSpec(projectName: "p", projectPath: "/tmp", subscription: subscription, demoScreen: "/dev/null")
        spec.resumeId = sid
        return spec
    }

    private func stop(_ tab: TerminalTab) { tab.processTerminated(source: tab.view, exitCode: 1) }

    /// Claude во вкладке вышел, сессию открыли из списка: она идет в той же вкладке, вторая не появляется.
    @Test func openingTheSessionOfAStoppedTabRestartsThatTab() async throws {
        try await withWorkspace { workspace, _ in
            workspace.open(session("s1"))
            workspace.open(session("s2"))
            let first = workspace.tabs[0]
            first.liveSessions = { [] }
            stop(first)
            var again = session("s1", subscription: "work")
            again.strict = true
            again.awake = true
            first.spec.remoteControl = true
            workspace.open(again, remoteControl: false)
            #expect(workspace.tabs.count == 2 && workspace.selected == first.id)
            await wait { first.running }
            #expect(first.running && first.spec.subscription == "work" && first.spec.strict && first.spec.resumeId == "s1")
            #expect(first.spec.awake && !first.spec.remoteControl)
            // из списка сессий Remote Control не выбирают: у вкладки остается свой
            first.spec.remoteControl = true
            stop(first)
            workspace.open(session("s1"))
            await wait { first.running }
            #expect(first.running && first.spec.remoteControl)
        }
    }

    /// «Продолжить» с телефона: та же вкладка тем же маршрутом, а сессию, которая идет в другой вкладке, вторым агентом не трогают.
    @Test func aPhoneResumesAStoppedTabOnItsOwnRoute() async throws {
        try await withWorkspace { workspace, _ in
            workspace.open(session("s1", subscription: "work"))
            workspace.open(session("s2"))
            let first = workspace.tabs[0], second = workspace.tabs[1], id = first.id.uuidString
            first.liveSessions = { [] }
            second.liveSessions = { [] }
            #expect(workspace.remoteTabResume(id) == nil && first.running)
            stop(first)
            #expect(workspace.remoteTabResume(id) == nil)
            await wait { first.running }
            #expect(first.running && first.spec.resumeId == "s1" && first.spec.subscription == "work" && workspace.tabs.count == 2)
            stop(first)
            second.sessionId = "s1"
            #expect(workspace.remoteTabResume(id) == .live && !first.running)
            #expect(workspace.remoteTabResume(UUID().uuidString) == .noTab)
        }
    }

    /// claude запускали руками в терминале: сессия открывается своей вкладкой, а не возвращает оболочку.
    @Test func sessionThatRanInATerminalOpensInATabOfItsOwn() async throws {
        try await withWorkspace { workspace, _ in
            var spec = LaunchSpec.terminal(name: "p", path: "/tmp", direct: true)
            spec.demoScreen = "/dev/null"
            workspace.open(spec)
            let shell = workspace.tabs[0]
            func record(_ pid: pid_t) throws -> AppState.Live {
                try JSONDecoder().decode(AppState.Live.self, from: Data(#"{"sessionId": "s1", "pid": \#(pid)}"#.utf8))
            }
            let live = try record(shell.shellPid)
            workspace.sync(with: [live])
            #expect(shell.sessionId == "s1")
            // claude вышел, оболочка идет
            workspace.sync(with: [])
            #expect(shell.sessionId == nil)
            // сессию между опросами продолжили в другом окне
            workspace.sync(with: [live])
            workspace.sync(with: [try record(getpid())])
            #expect(shell.sessionId == nil)
            // терминал завершился вместе с ним
            workspace.sync(with: [live])
            stop(shell)
            workspace.open(session("s1"))
            #expect(workspace.tabs.count == 2 && workspace.tabs[1].spec.resumeId == "s1" && !shell.running)
        }
    }

    /// /resume внутри агента: сессия завершившейся вкладки идет в соседней. Перезапуск переходит туда.
    @Test func stoppedTabDoesNotStartASecondAgentOnTheSession() async throws {
        try await withWorkspace { workspace, _ in
            workspace.open(session("s1"))
            workspace.open(session("s2"))
            let (first, second) = (workspace.tabs[0], workspace.tabs[1])
            first.liveSessions = { [] }
            stop(first)
            second.sessionId = "s1"
            workspace.selected = first.id
            first.restart()
            #expect(workspace.selected == second.id)
            await wait(0.5) { first.running }
            #expect(!first.running)
        }
    }

    /// В tabs.json прежних версий бывает две записи с одной сессией.
    @Test func sessionSavedTwiceComesBackInOneTab() async throws {
        let sid = "33333333-0000-4000-8000-000000000001"
        try await withWorkspace(saved: [tab("/tmp", sid: sid), tab("/tmp"), tab("/tmp", sid: sid, selected: true)]) { workspace, folder in
            var state = AppState()
            state.sessions = [listed(sid)]
            workspace.restore(live: [], state: state)
            #expect(workspace.tabs.map(\.sessionId) == [sid, nil] && workspace.selected == workspace.tabs[0].id)
            #expect(Workspace.SavedTab.read(folder.appendingPathComponent("tabs.json")).count == 2)
        }
    }

    private func state(proxy: String) throws -> AppState {
        var state = AppState()
        state.proxy = try JSONDecoder().decode(AppState.Proxy.self, from: Data(proxy.utf8))
        return state
    }

    /// Первый запуск после переезда: «напрямую» из старой открытой папки берется, только если его помнит закрытая запись.
    @Test func directRouteIsNotTakenFromTheOldFolder() throws {
        let routes = SessionRoutes(url: nil)
        let known = "33333333-0000-4000-8000-000000000002"
        routes.remember([(known, LaunchSpec(projectName: "p", projectPath: "/tmp", direct: true))])
        let direct = LaunchSpec(projectName: "p", projectPath: "/tmp", direct: true)
        func saved(_ spec: LaunchSpec, _ sid: String? = nil) -> Workspace.SavedTab { Workspace.SavedTab(spec, sessionId: sid, selected: false, id: nil) }
        let proxied = try state(proxy: #"{"configured": true, "strict": true, "defaultRoute": "proxy", "routes": {"terminal": "vps:home"}, "subscriptions": [{"name": "main"}, {"name": "home"}]}"#)
        let agent = saved(direct).moved(state: proxied, routes: routes)
        #expect(!agent.direct && agent.subscription == nil && agent.strict == true)
        let shell = saved(.terminal(name: "p", path: "/tmp", direct: true)).moved(state: proxied, routes: routes)
        #expect(!shell.direct && shell.subscription == "home" && shell.terminal == true)
        #expect(!saved(direct, "33333333-0000-4000-8000-000000000003").moved(state: proxied, routes: routes).direct)
        // сессия, которую и правда вели напрямую, и настройка «напрямую» остаются
        #expect(saved(direct, known).moved(state: proxied, routes: routes).direct)
        #expect(try saved(direct).moved(state: state(proxy: #"{"configured": true, "defaultRoute": "direct"}"#), routes: routes).direct)
        // proxy нет: напрямую идет все. Состояние не пришло: решает конфиг proxy на диске
        #expect(try saved(direct).moved(state: state(proxy: #"{"configured": false}"#), routes: routes).direct)
        let unknown = saved(direct).moved(state: AppState(), routes: routes, proxyOnDisk: true)
        #expect(!unknown.direct && unknown.strict == true)
        #expect(saved(direct).moved(state: AppState(), routes: routes, proxyOnDisk: false) == saved(direct))
    }

    @Test func tabsMoveToTheClosedFolderOnce() async throws {
        let old = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: old) }
        let oldTabs = old.appendingPathComponent("tabs.json"), mine = tab("/tmp", selected: true)
        Workspace.SavedTab.write([mine], to: oldTabs)
        Workspace.SavedTab.write([tab("/tmp"), tab("/tmp")], to: old.appendingPathComponent("tabs-previous.json"))
        let before = try Data(contentsOf: oldTabs)
        try await withWorkspace(old: old) { workspace, folder in
            workspace.restore(live: [], state: AppState())
            #expect(workspace.tabs.map { $0.id.uuidString.lowercased() } == [mine.id] && workspace.previousTabs.count == 2)
            let file = folder.appendingPathComponent("tabs.json")
            #expect(Workspace.SavedTab.read(file).count == 1)
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
            // прежней версии ее вкладки остаются
            let after = try Data(contentsOf: oldTabs)
            #expect(after == before)
            // следующий запуск старую папку не читает, даже если вкладок не осталось
            workspace.tabs.forEach { workspace.close($0.id) }
            let next = TabFiles(folder: folder, old: old).load { $0 }
            #expect(next.tabs.isEmpty && next.previous.count == 2)
        }
    }

    /// Старого файла не было: появившийся позже никто не прочитает.
    @Test func fileThatAppearsInTheOldFolderLaterIsIgnored() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let files = TabFiles(folder: base.appendingPathComponent("closed"), old: base.appendingPathComponent("old"))
        #expect(files.load { $0 }.tabs.isEmpty)
        Workspace.SavedTab.write([tab("/tmp")], to: base.appendingPathComponent("old/tabs.json"))
        #expect(files.load { $0 }.tabs.isEmpty)
    }

    private func listed(_ sid: String) -> AppState.Session {
        AppState.Session(id: sid, cwd: "/tmp", title: "t", branch: "", mtime: 1, size: 1, running: false, cwdExists: true, agent: "claude")
    }

    private func wait(_ seconds: Double = 10, _ ready: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !ready(), Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
    }
}
