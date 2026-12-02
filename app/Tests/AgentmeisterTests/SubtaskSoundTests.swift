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
