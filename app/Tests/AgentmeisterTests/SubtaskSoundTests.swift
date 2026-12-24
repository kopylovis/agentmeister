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

/// Workflow звучит, когда закончился целиком: с каждым из десятков его агентов звук стал бы помехой.
@Test func subtaskSoundOncePerWorkflow() {
    func flow(_ state: SubFlow.State, _ done: Bool) -> [SubFlow] {
        var a = agent("a", done)
        a.flow = "wf_1"
        return [SubFlow(id: "wf_1", name: "review", state: state, started: now, at: now, agents: [a])]
    }
    func ended(_ old: [SubFlow], _ new: [SubFlow]) -> Bool {
        SubtaskSound.ended(oldAgents: [], newAgents: [], oldShells: [], newShells: [], oldFlows: old, newFlows: new, now: now)
    }
    #expect(!ended(flow(.running, false), flow(.running, true)))
    #expect(ended(flow(.running, true), flow(.done, true)) && ended(flow(.running, false), flow(.failed, true)))
    #expect(!ended(flow(.running, false), flow(.stopped, true)) && !ended([], flow(.done, true)))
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
            if let task = workspace.trackSubtasks({ _, _ in SessionSubtasks(shells: [shell]) }) { return task }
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
    #expect(workspace.trackSubtasks { _, _ in SessionSubtasks(shells: [running]) } == nil && tab.shells.isEmpty)
}

/// Вкладка подзадачи закрывалась без вопроса, хотя в ней шел сервер: фоновые команды читались только у корневых вкладок.
@MainActor
@Test func workInsideASubtaskTabIsSeen() async throws {
    let workspace = Workspace()
    let parent = TerminalTab(spec: LaunchSpec(projectName: "parent", projectPath: "/tmp", demoScreen: "/dev/null"))
    let child = TerminalTab(spec: LaunchSpec(projectName: "child", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { [parent, child].forEach { $0.terminate() } }
    child.spec.parent = parent.id
    workspace.tabs = [parent, child]
    child.sessionId = "subtask-tab-test"
    let server = BackgroundShell(id: "s", description: "", command: "npm run dev", output: nil, started: Date(), status: nil, exitCode: nil, finishedAt: nil)
    #expect(RunningWork(child).isEmpty)
    // опрос пропускается, если то же окно спросил соседний тест
    for _ in 0..<100 where child.shells.isEmpty {
        await workspace.trackSubtasks { _, _ in SessionSubtasks(shells: [server]) }?.value
        if child.shells.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    }
    #expect(RunningWork(child) == RunningWork(commands: ["npm run dev"]) && RunningWork(parent).isEmpty)
}
