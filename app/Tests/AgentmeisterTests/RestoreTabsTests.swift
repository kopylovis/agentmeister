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
        let direct = try roundTrip(.terminal(name: "p", path: "/tmp/p", direct: true), sid: nil).spec(resume: nil)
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
}
