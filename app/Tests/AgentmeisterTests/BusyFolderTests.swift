import AppKit
import Foundation
import Testing
@testable import Agentmeister

@Test func workingCopyIsTheNearestOne() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? fm.removeItem(atPath: base) }
    func folder(_ name: String) throws -> String {
        let path = base + "/" + name
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }
    let app = try folder("App")
    _ = try folder("App/.git")
    try "ref: refs/heads/main\n".write(toFile: app + "/.git/HEAD", atomically: true, encoding: .utf8)
    let src = try folder("App/src/ui"), tree = try folder("App/.claude/worktrees/fix")
    try "gitdir: /elsewhere\n".write(toFile: tree + "/.git", atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: base + "/alias", withDestinationPath: app)
    let root = try #require(WorkingCopy.root(of: app))
    #expect(root.hasSuffix("/App"))
    #expect(WorkingCopy.root(of: src) == root && WorkingCopy.root(of: base + "/alias/src") == root)
    // у worktree своя копия, папка .git без HEAD это не репозиторий
    #expect(WorkingCopy.root(of: tree) == root + "/.claude/worktrees/fix")
    _ = try folder("App/empty/.git")
    #expect(WorkingCopy.root(of: app + "/empty") == root)
    #expect(WorkingCopy.root(of: try folder("plain")) == nil && WorkingCopy.root(of: base + "/gone") == nil)
}

@MainActor
@Test func matesAreAgentsOfTheSameWorkingCopy() {
    _ = NSApplication.shared
    func tab(_ path: String, _ agent: LaunchSpec.Agent = .claude, terminal: Bool = false) -> TerminalTab {
        var spec = LaunchSpec(projectName: "test", projectPath: path, agent: agent, demoScreen: "/dev/null")
        spec.terminal = terminal
        return TerminalTab(spec: spec)
    }
    let workspace = Workspace()
    let tabs = [tab("/p/app"), tab("/p/app/src", .codex), tab("/p/tree"), tab("/p/app", terminal: true), tab("/plain"), tab("/plain")]
    defer { tabs.forEach { $0.terminate() } }
    workspace.tabs = tabs
    let roots = ["/p/app": "/p/app", "/p/app/src": "/p/app", "/p/tree": "/p/tree"]
    func mates(_ path: String) -> [UUID?] { workspace.mates(at: path, state: AppState(), roots: roots).map(\.tab) }
    func mates(_ tab: TerminalTab) -> [UUID?] { workspace.mates(of: tab, state: AppState(), roots: roots).map(\.tab) }
    #expect(mates(tabs[0]) == [tabs[1].id])
    #expect(mates(tabs[1]) == [tabs[0].id])
    #expect(mates("/p/app") == [tabs[0].id, tabs[1].id])
    #expect(mates(tabs[2]).isEmpty)
    // вне git и пока корни не прочитаны подсказки нет
    #expect(mates(tabs[4]).isEmpty && mates("/new").isEmpty)
    // сессия открыта в папке проекта, но работает в своей копии (--worktree): соседи у нее там
    let before = LiveSessions.shared.list
    defer { LiveSessions.shared.set(before) }
    tabs[0].sessionId = "s0"
    LiveSessions.shared.set([AppState.Live(sessionId: "s0", pid: 1, cwd: "/p/tree", status: nil, name: nil, bridgeSessionId: nil)])
    #expect(mates(tabs[0]) == [tabs[2].id] && mates(tabs[1]).isEmpty && mates("/p/app") == [tabs[1].id])
    LiveSessions.shared.set([AppState.Live(sessionId: "s0", pid: 1, cwd: "/unread", status: nil, name: nil, bridgeSessionId: nil)])
    #expect(mates(tabs[0]) == [tabs[1].id])
    tabs[1].running = false
    #expect(mates(tabs[0]).isEmpty)
}
