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
    private func withWorkspace(saved: [Workspace.SavedTab] = [], previous: [Workspace.SavedTab] = [],
                               _ body: (Workspace, URL) async throws -> Void) async throws {
        _ = NSApplication.shared
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        Workspace.SavedTab.write(saved, to: folder.appendingPathComponent("tabs.json"))
        if !previous.isEmpty { Workspace.SavedTab.write(previous, to: folder.appendingPathComponent("tabs-previous.json")) }
        // лист с вопросом после сбоя тесту не нужен, а ключ общий с приложением
        let clean = UserDefaults.standard.object(forKey: Workspace.cleanExitKey)
        UserDefaults.standard.set(true, forKey: Workspace.cleanExitKey)
        defer { UserDefaults.standard.set(clean, forKey: Workspace.cleanExitKey) }
        let workspace = Workspace(tabsFolder: folder, routes: SessionRoutes(url: nil))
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
            workspace.restore(live: [], projects: [], sessions: [])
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
            workspace.restore(live: [], projects: [], sessions: [listed(sid)])
            #expect(workspace.tabs.map(\.sessionId) == [sid, nil] && workspace.selected == workspace.tabs[0].id)
            #expect(Workspace.SavedTab.read(folder.appendingPathComponent("tabs.json")).count == 2)
        }
    }

    private func listed(_ sid: String) -> AppState.Session {
        AppState.Session(id: sid, cwd: "/tmp", title: "t", branch: "", mtime: 1, size: 1, running: false, cwdExists: true, agent: "claude")
    }

    private func wait(_ seconds: Double = 3, _ ready: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !ready(), Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
    }
}
