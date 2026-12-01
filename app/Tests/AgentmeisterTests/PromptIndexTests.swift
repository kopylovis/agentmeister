import AppKit
import SwiftTerm
import Testing
@testable import Agentmeister

/// Запрос Claude Code в выводе: знак ❯ на цветном фоне.
private func claudePrompt(_ text: String) -> String { "\u{1b}[44m❯ \(text)\u{1b}[0m\r\n" }

private func marks(_ pass: PromptIndex.Pass) -> [String]? {
    if case .scan(let scan) = pass { return scan.marks.map(\.text) }
    return nil
}

@MainActor @Test func promptScanFindsMarksOnLiveScreen() {
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.feed(text: claudePrompt("first") + "answer\r\n" + claudePrompt("second"))
    let index = PromptIndex()
    #expect(marks(index.update(TerminalRef(view: view), agent: .claude)) == ["first", "second"])
}

@MainActor @Test func promptRescanWaitsForWidthToSettle() {
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.feed(text: claudePrompt("first") + "answer\r\n")
    let index = PromptIndex()
    let ref = TerminalRef(view: view)
    let start = Date()
    #expect(marks(index.update(ref, agent: .claude, now: start)) == ["first"])
    view.setFrameSize(NSSize(width: 600, height: 400))
    // пока ширина не простояла PromptIndex.settle, прокрутку заново не читаем
    if case .settling = index.update(ref, agent: .claude, now: start) {} else { Issue.record("expected settling") }
    if case .settling = index.update(ref, agent: .claude, now: start.addingTimeInterval(0.1)) {} else { Issue.record("expected settling") }
    #expect(marks(index.update(ref, agent: .claude, now: start.addingTimeInterval(PromptIndex.settle + 0.05))) == ["first"])
}

@Test func mergedReusesResultWhileInputsStay() {
    let index = PromptIndex()
    let marks = [PromptMark(row: 3, text: "build it")]
    let prompt = SessionPrompt(text: "build it", date: .distantPast, agent: .claude)
    let first = index.merged(marks, [prompt], agent: .claude)
    #expect(first.count == 1 && first[0].mark == marks[0])
    let next = SessionPrompt(text: "and test", date: .distantPast, agent: .claude)
    #expect(index.merged(marks, [prompt, next], agent: .claude).count == 2)
}
