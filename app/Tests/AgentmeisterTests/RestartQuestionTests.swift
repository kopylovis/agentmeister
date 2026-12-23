import Foundation
import Testing
@testable import Agentmeister

private let ru = L("ru")

/// Без согласия ни перезапуск, ни смена маршрута ничего не делают. Ответ подставной и общий, поэтому по порядку.
@Suite(.serialized) @MainActor struct RestartQuestionTests {
    private func tab(direct: Bool = false, agent: LaunchSpec.Agent = .codex) -> TerminalTab {
        var spec = LaunchSpec(projectName: "p", projectPath: NSTemporaryDirectory(), agent: agent)
        spec.direct = direct
        return TerminalTab(spec: spec)
    }

    @Test func nothingChangesWithoutConsent() {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        var asked: [String] = []
        TerminalTab.confirm = { asked.append($0.title); return false }
        let tab = tab(direct: true)
        let (before, running) = (tab.spec, tab.running)
        tab.askRestart()
        tab.askProxy()
        tab.askSubscription("backup")
        tab.askStrict()
        #expect(asked.count == 4 && tab.spec == before && tab.running == running && tab.pendingRestart == nil)
    }

    @Test func aTabWaitingForTheUpdateIsNotAskedAgain() {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        var asked = 0
        TerminalTab.confirm = { _ in asked += 1; return false }
        let tab = tab(agent: .claude)
        tab.pendingRestart = PendingRestart()
        tab.askRestart()
        #expect(asked == 0)
    }

    @Test func questionSaysWhatStopsAndWhereTheTrafficGoes() {
        let work = RunningWork(answering: true, commands: ["npm run dev"])
        let restart = RestartQuestion(.restart, tab: tab(), proxy: nil, work: work, l: ru)
        #expect(restart.text.contains("npm run dev") && restart.text.contains("остановится"))
        let quiet = RestartQuestion(.restart, tab: tab(), proxy: nil, work: RunningWork(), l: ru)
        #expect(!quiet.text.contains("остановится") && quiet.text.contains("с того же места"))
        let route = RestartQuestion(.subscription("backup"), tab: tab(direct: true), proxy: nil, work: RunningWork(), l: ru)
        #expect(route.text.contains("Сейчас напрямую, станет proxy backup"))
    }
}
