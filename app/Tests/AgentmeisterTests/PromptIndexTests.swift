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

/// Запрос Claude Code блоком на фоне bg: ❯ в первой строке (если она не затерта), дальше отступ продолжения.
private func claudeBlock(_ lines: [String], bg: String = "48;5;237", head: Bool = true) -> String {
    lines.enumerated().filter { head || $0.offset > 0 }
        .map { "\u{1b}[\(bg)m\($0.offset == 0 ? "❯" : " ") \($0.element)\u{1b}[0m\r\n" }.joined()
}

@MainActor @Test func promptBlockWithoutArrowIsFound() {
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.feed(text: claudeBlock(["first", "first, second line"]) + "answer\r\n  indented answer\r\n"
              + claudeBlock(["1) lost line", "2) shown line of the prompt", "wrapped tail"], head: false))
    let index = PromptIndex()
    guard case .scan(let scan) = index.update(TerminalRef(view: view), agent: .claude) else {
        Issue.record("expected scan")
        return
    }
    #expect(scan.marks.map(\.text) == ["first", "2) shown line of the prompt"])
    #expect(scan.marks.map(\.headless) == [false, true])
}

@MainActor @Test func promptBackgroundComesFromOutput() {
    // другая тема Claude Code: фон запроса truecolor, и блок без ❯ узнается по нему же
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    let bg = "48;2;230;230;230"
    view.feed(text: claudeBlock(["first"], bg: bg) + "answer\r\n" + claudeBlock(["x", "second prompt line"], bg: bg, head: false)
              + claudeBlock(["x", "other background"], bg: "48;5;22", head: false))
    #expect(marks(PromptIndex().update(TerminalRef(view: view), agent: .claude)) == ["first", "second prompt line"])
}

@Test func headlessMarkMatchesLaterLineOfPrompt() {
    let marks = [PromptMark(row: 1, text: "build it"),
                 PromptMark(row: 9, text: "2) по поводу ai кода, что можно", headless: true)]
    let prompts = [SessionPrompt(text: "build it", date: .distantPast, agent: .claude),
                   SessionPrompt(text: "1) подключи версию\n2) по поводу ai кода, что можно вынести", date: .distantPast, agent: .claude)]
    let entries = SessionPrompts.merge(marks, prompts, agent: .claude)
    #expect(entries.map(\.mark) == marks)
    #expect(entries.map(\.text) == prompts.map(\.text))
    // короткая строка без ❯ с перепиской не сверяется: такой кусок найдется и в чужом запросе
    let short = SessionPrompts.merge([PromptMark(row: 9, text: "2) по", headless: true)], [prompts[1]], agent: .claude)
    #expect(short.count == 2 && short[0].mark == nil)
}
