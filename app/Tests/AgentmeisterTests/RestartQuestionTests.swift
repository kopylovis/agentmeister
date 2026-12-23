import AppKit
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
        tab.askDirect()
        tab.askRemoteControl()
        #expect(asked.count == 6 && tab.spec == before && tab.running == running && tab.pendingRestart == nil)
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
        let restart = Question(.restart, tab: tab(), proxy: nil, work: work, l: ru)
        #expect(restart.text.contains("npm run dev") && restart.text.contains("остановится"))
        let quiet = Question(.restart, tab: tab(), proxy: nil, work: RunningWork(), l: ru)
        #expect(!quiet.text.contains("остановится") && quiet.text.contains("с того же места"))
        let route = Question(.subscription("backup"), tab: tab(direct: true), proxy: nil, work: RunningWork(), l: ru)
        #expect(route.text.contains("Сейчас напрямую, станет proxy backup"))
    }

    /// Enter, набранный в терминал, ничего не перезапустит, Esc отменяет.
    @Test func enterDoesNotAgree() throws {
        _ = NSApplication.shared
        let panel = QuestionPanel(Question(title: "t", text: "x", button: "Да", destructive: true))
        func press(_ code: UInt16, _ text: String) throws {
            panel.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                                               context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
        }
        try press(36, "\r")
        #expect(panel.answer == nil)
        try press(53, "\u{1b}")
        #expect(panel.answer == false)
    }

    @Test func leavingTheProxyIsRed() {
        let q = Question(.direct, tab: tab(), proxy: nil, work: RunningWork(), l: ru)
        #expect(q.destructive && q.text.contains("настоящий IP") && !q.text.contains("\n"))
    }
}

/// Диалог открывают и из действия кнопки SwiftUI. Пока оно ждет ответа, другие кнопки SwiftUI молчат, поэтому кнопки и
/// галочка диалога должны быть из AppKit.
@MainActor
@Test func questionButtonsAreAppKitAndAnswer() throws {
    func controls(_ view: NSView?) -> [NSButton] { (view?.subviews ?? []).flatMap { ($0 as? NSButton).map { [$0] } ?? controls($0) } }
    let question = Question(title: "T", text: "t", button: "Go", cancel: "No", option: "Too")
    for (title, agreed) in [("Go", true), ("No", false)] {
        let panel = QuestionPanel(question)
        panel.layoutIfNeeded()
        let all = controls(panel.contentView)
        #expect(Set(all.map(\.title)) == ["Go", "No", "Too"])
        try #require(all.first { $0.title == "Too" }).performClick(nil)
        try #require(all.first { $0.title == title }).performClick(nil)
        #expect(panel.answer == agreed && panel.option)
    }
}
