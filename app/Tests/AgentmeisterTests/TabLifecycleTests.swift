import AppKit
import Foundation
import Testing
@testable import Agentmeister

private func spec(_ agent: LaunchSpec.Agent = .claude) -> LaunchSpec {
    LaunchSpec(projectName: "test", projectPath: "/tmp", agent: agent, demoScreen: "/dev/null")
}

@MainActor
@Test func closingABackgroundTabKeepsTheSelectedOne() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tabs = (0..<4).map { _ in TerminalTab(spec: spec()) }
    defer { tabs.forEach { $0.terminate() } }
    workspace.tabs = tabs
    workspace.selected = tabs[3].id
    workspace.close(tabs[0].id)
    #expect(workspace.selected == tabs[3].id)
    workspace.close(tabs[3].id)
    #expect(workspace.selected == tabs[2].id)
}

@Test func tabShellReturnsTheExitCodeOfTheAgent() throws {
    for (job, code) in [("", 7), ("/usr/bin/true", 7), ("", 0)] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-f", "-c", TerminalTab.shellScript, "/bin/sh", "-c", "exit \(code)"]
        // задания перезапуска лежат в домашней папке: тесту нужна пустая
        task.environment = ["HOME": "/var/empty", "TTY": "/dev/ttys-test", "MNRH_RESTART_JOB": job]
        try task.run()
        task.waitUntilExit()
        #expect(task.terminationStatus == Int32(code))
    }
}

@Test func freshSessionDropsTheFlagsThatContinueTheOldOne() {
    var s = spec(.ori)
    s.oriSession = "ses_amold"
    s.resumeId = "old"
    s.firstPrompt = "сделай"
    s.images = ["/tmp/a.png"]
    s.extraFlags = ["--resume", "id", "--fork-session", "--model", "opus", "--resume=x", "-c", "--session-id", "y", "--verbose"]
    s.startOver()
    #expect(s.resumeId == nil && s.oriSession == nil && s.firstPrompt.isEmpty && s.images.isEmpty)
    #expect(s.extraFlags == ["--model", "opus", "--verbose"])
    #expect(LaunchSpec.withoutResume(["--resume", "--verbose"]) == ["--verbose"])
}

@MainActor
@Test func updateOverlayIsNotLeftByARestartAlreadyInProgress() async throws {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    tab.restart()
    tab.restartWithUpdate(note: "обновляю")
    #expect(!tab.updatingAgent)
}

@MainActor
@Test func freshOriTabGetsItsOwnSession() async throws {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec(.ori))
    defer { tab.terminate() }
    let old = try #require(tab.sessionId)
    tab.fresh()
    let end = Date().addingTimeInterval(5)
    while tab.sessionId == old, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
    #expect(tab.sessionId != old && tab.sessionId == tab.spec.oriSession && tab.spec.resumeId == nil)
}

@MainActor
@Test func tabsOnADiskThatIsNotMountedAreKept() {
    let mounted: (String) -> Bool = { $0 == "/Volumes/Work" }
    #expect(Workspace.onMissingVolume("/Volumes/Backup/app", exists: mounted))
    #expect(!Workspace.onMissingVolume("/Volumes/Work/app", exists: mounted))  // диск на месте, папку удалили
    #expect(!Workspace.onMissingVolume("/Users/me/app", exists: mounted))
    #expect(!Workspace.onMissingVolume("/Volumes", exists: mounted))
}

@MainActor
@Test func renamedTabKeepsTheNewTitleWhileTheAgentSendsTheOldOne() {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    tab.sessionId = "a"
    tab.title = "✳ Old"
    tab.showRenamed("New", session: "a")
    #expect(tab.title == "✳ New")
    #expect(tab.titleAfterRename("⠂ Old") == "⠂ New")
    // второе переименование подряд: агент может прислать и первое название, и второе
    tab.showRenamed("Newer", session: "a")
    #expect(tab.titleAfterRename("✳ Old") == "✳ Newer")
    #expect(tab.titleAfterRename("✳ New") == "✳ Newer")
    // агент обновил название сам: дальше верим ему
    #expect(tab.titleAfterRename("✳ Newer") == "✳ Newer")
    #expect(tab.titleAfterRename("✳ Old") == "✳ Old")
    // в другой сессии той же вкладки замены нет
    tab.showRenamed("Mine", session: "a")
    tab.sessionId = "b"
    #expect(tab.titleAfterRename("✳ Old") == "✳ Old")
}

@Test func titleMarkIsSplitFromTheName() {
    #expect(TerminalTab.splitTitle("✳ Fix login") == ("✳ ", "Fix login"))
    #expect(TerminalTab.splitTitle("A plan") == ("", "A plan"))
    #expect(TerminalTab.splitTitle("Fix") == ("", "Fix"))
}
