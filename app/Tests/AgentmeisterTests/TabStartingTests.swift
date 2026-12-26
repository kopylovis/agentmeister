import AppKit
import Foundation
import Testing
@testable import Agentmeister

@MainActor
@Test func startingTabTellsThePhoneTheStep() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { tab.terminate() }
    workspace.tabs = [tab]
    // демо-вкладка не запускается
    #expect(workspace.remoteTabs().first?.starting == nil)
    let at = Date()
    tab.boot = TabStarting(kind: .resume, at: at)
    #expect(workspace.remoteTabs().first?.starting == TabStarting(kind: .resume, step: .launch, at: at))
    // Claude Code записался в реестр, поля ввода еще нет
    tab.status = "idle"
    let shown = workspace.remoteTabs().first
    #expect(shown?.starting?.step == .agent)
    #expect((shown?.json["starting"] as? [String: Any])?["kind"] as? String == "resume")
    // уже спрашивает: показывать надо вопрос, и назад запуск не вернется
    tab.status = "waiting"
    #expect(workspace.remoteTabs().first?.starting == nil && tab.boot == nil)
    tab.status = "idle"
    #expect(workspace.remoteTabs().first?.starting == nil)
}

@MainActor
@Test func startingEndsByItself() {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { tab.terminate() }
    tab.boot = TabStarting(kind: .new, at: Date(timeIntervalSinceNow: -TabStarting.limit - 1))
    #expect(tab.remoteStarting() == nil && tab.boot == nil)
}

@MainActor
@Test func restartingTabIsStoppingNotExited() {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { tab.terminate() }
    tab.restart()
    #expect(tab.remoteStarting()?.kind == .restart && tab.remoteStarting()?.step == .stop)
}

@Test func readyIsTheInputNotTheOldScreen() {
    let rule = String(repeating: "─", count: 40)
    let input = ["⏺ Done", rule, "❯ ", rule, "  ? for shortcuts"]
    // поле осталось от прежнего процесса: в реестре новой сессии еще нет
    #expect(!TabStarting.ready(input, agent: "claude", status: nil))
    #expect(TabStarting.ready(input, agent: "claude", status: "idle"))
    #expect(!TabStarting.ready(["", ""], agent: "claude", status: "idle"))
    #expect(TabStarting.ready([], agent: "claude", status: "waiting"))
    #expect(!TabStarting.ready(["", ""], agent: "codex", status: nil))
    #expect(TabStarting.ready(["", "› Ask Codex"], agent: "codex", status: nil))
    #expect(!TabStarting.ready(["  "], agent: "agy", status: nil) && TabStarting.ready(["Antigravity"], agent: "agy", status: nil))
}
