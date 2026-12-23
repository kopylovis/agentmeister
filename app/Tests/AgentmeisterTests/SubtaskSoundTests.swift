import Foundation
import Testing
@testable import Agentmeister

private let now = Date()

private func agent(_ id: String, _ finished: Bool, ago: TimeInterval = 5) -> SubAgent {
    SubAgent(id: id, description: id, type: "Explore", file: "", modified: now.addingTimeInterval(-ago), finished: finished)
}

private func shell(_ id: String, _ status: String?) -> BackgroundShell {
    BackgroundShell(id: id, description: id, command: id, output: nil, started: now.addingTimeInterval(-60),
                    status: status, exitCode: status == "completed" ? 0 : nil, finishedAt: status == nil ? nil : now)
}

@Test func subtaskSoundOnAgentThatWasRunning() {
    #expect(SubtaskSound.ended(oldAgents: [agent("a", false)], newAgents: [agent("a", true)], oldShells: [], newShells: [], now: now))
}

@Test func subtaskSoundSilentForAgentsFinishedBeforeFirstPoll() {
    #expect(!SubtaskSound.ended(oldAgents: [], newAgents: [agent("a", true)], oldShells: [], newShells: [], now: now))
    #expect(!SubtaskSound.ended(oldAgents: [agent("a", true)], newAgents: [agent("a", true)], oldShells: [], newShells: [], now: now))
}

@Test func subtaskSoundSilentForAbandonedAgent() {
    // 10 минут без записи: агента бросила упавшая сессия, а не он закончил
    #expect(!SubtaskSound.ended(oldAgents: [agent("a", false, ago: 590)], newAgents: [agent("a", true, ago: 601)],
                                oldShells: [], newShells: [], now: now))
}

@Test func subtaskSoundOnShellThatCompleted() {
    #expect(SubtaskSound.ended(oldAgents: [], newAgents: [], oldShells: [shell("s", nil)], newShells: [shell("s", "completed")], now: now))
    #expect(SubtaskSound.ended(oldAgents: [], newAgents: [], oldShells: [shell("s", nil)], newShells: [shell("s", "failed")], now: now))
}

@Test func subtaskSoundSilentForKilledShell() {
    #expect(!SubtaskSound.ended(oldAgents: [], newAgents: [], oldShells: [shell("s", nil)], newShells: [shell("s", "killed")], now: now))
}

/// Подзадачи читаются без окна: телефон и другой Mac видят, что команда закончилась, даже если полосы вкладок на
/// экране нет.
@MainActor
@Test func subtasksAreTrackedWithoutAWindow() async throws {
    let workspace = Workspace()
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
    workspace.tabs = [tab]
    tab.sessionId = "subtasks-test"
    func state() -> [String] { workspace.remoteTabs().first?.ring.map(\.state) ?? [] }
    let running = BackgroundShell(id: "s", description: "Build", command: "make", output: nil, started: Date(), status: nil, exitCode: nil, finishedAt: nil)

    // соседний тест мог спросить то же окно в этот момент, и тогда опрос пропускается: ждем своей очереди
    func poll(_ shell: BackgroundShell) async throws -> Task<Void, Never>? {
        for _ in 0..<500 {
            if let task = workspace.trackSubtasks({ _ in ([], [shell]) }) { return task }
            try await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    try await poll(running)?.value
    #expect(state() == ["running"] && workspace.remoteTabs().first?.working == 1)
    let killed = running.finished("killed", code: nil, at: Date())
    try await poll(killed)?.value
    #expect(state() == ["failed"] && workspace.remoteTabs().first?.working == 0)

    // пока читали, вкладка перешла на другую сессию: чужое не берем
    let late = try await poll(running)
    tab.sessionId = "other"
    await late?.value
    #expect(tab.shells == [killed])
    // сессии больше нет: и подзадач тоже
    tab.sessionId = nil
    #expect(workspace.trackSubtasks { _ in ([], [running]) } == nil && tab.shells.isEmpty)
}
