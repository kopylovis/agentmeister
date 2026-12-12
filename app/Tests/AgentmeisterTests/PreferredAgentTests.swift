import Foundation
import Testing
@testable import Agentmeister

@MainActor @Test func preferredAgentFallsBackToAnInstalledOne() {
    var state = AppState()
    // старый agentmeister не пишет installed: все агенты считаются установленными
    #expect(state.availableAgents == LaunchSpec.Agent.allCases)
    state.installed = ["claude": false, "codex": true, "agy": false]
    #expect(state.availableAgents == [.codex])
    // агент из настроек удалили: новая сессия идет первым установленным, а не вкладкой, которая сразу умрет
    #expect(state.preferredAgent == .codex)
    state.installed = ["claude": false, "codex": false, "agy": false]
    #expect(state.preferredAgent == AgentPrefs.preferredAgent)  // ставить нечего: остается выбор из настроек
}
