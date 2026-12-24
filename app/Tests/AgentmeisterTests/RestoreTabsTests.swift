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
                               _ body: (Workspace, URL) throws -> Void) throws {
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
        try body(workspace, folder)
    }

    private func tab(_ path: String, sid: String? = nil, selected: Bool = false) -> Workspace.SavedTab {
        Workspace.SavedTab(LaunchSpec(projectName: "p", projectPath: path), sessionId: sid, selected: selected, id: UUID())
    }

    /// «Вернуть» без диска: вкладка с него пропадала совсем.
    @Test func reopeningThePreviousSetKeepsTabsOfAnUnpluggedDisk() throws {
        let away = tab("/Volumes/agentmeister-no-such-disk/app", selected: true), deleted = tab("/tmp/agentmeister-no-such-folder")
        try withWorkspace(previous: [away, tab("/tmp"), deleted]) { workspace, folder in
            workspace.restore(live: [], projects: [], sessions: [])
            #expect(workspace.previousTabs.count == 3 && workspace.tabs.isEmpty)
            workspace.reopenPrevious()
            #expect(workspace.tabs.map(\.spec.projectPath) == ["/tmp"] && workspace.previousTabs.isEmpty)
            let kept = Workspace.SavedTab.read(folder.appendingPathComponent("tabs.json"))
            #expect(kept.map(\.projectPath) == [away.projectPath, "/tmp"] && kept[0].id == away.id && !kept[0].selected)
        }
    }
}
