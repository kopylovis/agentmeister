import AppKit
import SwiftTerm
import Testing
@testable import Agentmeister

@MainActor private func promptScreen(_ text: String) throws -> TerminalContentSnapshot {
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.feed(text: text)
    return try #require(view.terminalContentSnapshot(region: .viewport))
}

@MainActor @Test func promptClicksCountCharactersAndDragsUseTheHighlightedText() throws {
    let screen = try promptScreen("──────────────\r\n❯\u{a0}аб界e\u{301} xy xy")
    let line = try #require(PromptMouseLine(screen, agent: .claude))
    #expect(line.offset(row: 1, column: 0) == 0)
    #expect(line.offset(row: 1, column: 1) == 0)
    #expect(line.offset(row: 1, column: 4) == 2)
    #expect(line.offset(row: 1, column: 5) == 2)
    #expect(line.offset(row: 1, column: 6) == 3)
    #expect(line.offset(row: 0, column: 6) == nil)
    #expect(line.movement(to: 3) == String(repeating: "\u{1b}[D", count: 7))
    #expect(line.selection(from: 4, to: 2, word: false, selected: "界é") == 2..<4)
    #expect(line.selection(from: 9, to: 9, word: true, selected: "xy") == 8..<10)
    #expect(line.selection(from: 2, to: 4, word: false, selected: "xy") == nil)
    // the highlight also covers the prompt mark, blanks after the text and the rows around it
    #expect(line.selection(from: 0, to: line.length, word: false, selected: "❯\u{a0}аб界é xy xy  ") == 0..<10)
    #expect(line.selection(from: 8, to: line.length, word: false, selected: "xy\n\n") == 8..<10)
    #expect(line.selection(from: 8, to: line.length, word: false, selected: "xy\n────") == 8..<10)
    #expect(line.selection(from: 8, to: line.length, word: false, selected: "xz\nanswer") == nil)
}

@MainActor @Test func aHighlightThatCatchesTheMarkTheRuleOrTheOutputStillErasesItsInputPart() throws {
    let screen = try promptScreen("answer\r\n──────────────\r\n❯\u{a0}аб界e\u{301} xy xy")
    let line = try #require(PromptMouseLine(screen, agent: .claude))
    // from the output above or the rule with the session name in it down into the input
    #expect(line.selection(from: 0, to: 4, word: false, selected: "answer\n── agentmeister ──\n❯\u{a0}аб界é") == 0..<4)
    #expect(line.selection(from: 0, to: 4, word: false, selected: "─────\n❯\u{a0}аб界é") == 0..<4)
    // the whole input with the border and the hints under it
    #expect(line.selection(from: 0, to: line.length, word: false,
                           selected: "answer\n────\n❯\u{a0}аб界é xy xy\n────\n? for shortcuts") == 0..<10)
    #expect(line.selection(from: 8, to: line.length, word: false, selected: "xy\nanswer") == 8..<10)
    // something outside the input only where the highlight goes past the input start or end
    #expect(line.selection(from: 2, to: 4, word: false, selected: "answer\n界é") == nil)
    #expect(line.selection(from: 0, to: 4, word: false, selected: "❯ аб界é\nanswer") == nil)
    #expect(line.selection(from: 0, to: 4, word: false, selected: "answer\n❯ аб界") == nil)
}

@MainActor @Test func aClickPutsTheCursorAtTheNearestCharacterBoundary() throws {
    let screen = try promptScreen("──────────────\r\n❯\u{a0}аб界e\u{301} xy xy")
    let line = try #require(PromptMouseLine(screen, agent: .claude))
    #expect(line.caretOffset(row: 1, column: 0.3) == 0)
    #expect(line.caretOffset(row: 1, column: 2.4) == 0)
    #expect(line.caretOffset(row: 1, column: 2.6) == 1)
    // the wide character takes columns 4 and 5
    #expect(line.caretOffset(row: 1, column: 4.9) == 2)
    #expect(line.caretOffset(row: 1, column: 5.1) == 3)
    #expect(line.caretOffset(row: 1, column: 12.7) == 10)
    #expect(line.caretOffset(row: 1, column: 40) == 10)
    #expect(line.caretOffset(row: 0, column: 3) == nil)
}

@MainActor @Test func promptMouseEditingWorksOnTheContinuationRowsOfALongPrompt() throws {
    let claude = try promptScreen("──────────────\r\n❯ first row\r\n  second")
    // the row end counts as one character, a wrap point and a line break alike
    #expect(try #require(PromptMouseLine(claude, agent: .claude)).movement(to: 1) == String(repeating: "\u{1b}[D", count: 15))
    let codex = try promptScreen("\u{1b}[1m›\u{1b}[0m first\r\n\r\n  third")
    #expect(PromptMouseLine(codex, agent: .codex) != nil)
    let output = try promptScreen("answer\r\n  indented")
    #expect(PromptMouseLine(output, agent: .codex) == nil)
    #expect(PromptMouseLine(output, agent: .claude) == nil)
}

@MainActor @Test func clicksAndHighlightsReachEveryRowOfAMultiLinePrompt() throws {
    // the cursor on the middle row, an empty line in the prompt, then the border under the input
    let screen = try promptScreen("──────────────\r\n❯ alpha beta\r\n  gamma\r\n\r\n  delta\r\n──────────────\u{1b}[3;5H")
    let line = try #require(PromptMouseLine(screen, agent: .claude))
    #expect(line.rowRange == 1...4)
    #expect(line.length == 23)
    #expect(line.offset(row: 1, column: 8) == 6)
    #expect(line.offset(row: 1, column: 30) == 10)
    #expect(line.offset(row: 3, column: 9) == 17)
    #expect(line.offset(row: 4, column: 4) == 20)
    #expect(line.offset(row: 5, column: 4) == nil)
    // the cursor stands after "ga" on the row of "gamma"
    #expect(line.movement(to: 6) == String(repeating: "\u{1b}[D", count: 7))
    #expect(line.movement(to: 20) == String(repeating: "\u{1b}[C", count: 7))
    #expect(line.position(of: 6)! == (1, 8))
    #expect(line.position(of: 17)! == (3, 2))
    #expect(line.position(of: 20)! == (4, 4))
    // a highlight from "beta" to "del": rows come with their indent, the empty row as nothing
    #expect(line.selection(from: 6, to: 21, word: false, selected: "beta\n  gamma\n\n  del") == 6..<21)
    #expect(line.selection(from: 6, to: 21, word: false, selected: "beta\n  gamma\n\n  de") == nil)
    #expect(line.selection(from: 0, to: 23, word: false, selected: "❯ alpha beta\n  gamma\n\n  delta\n──────") == 0..<23)
}

@MainActor @Test func codexInputEndsAtTheFirstEmptyRowUnderTheCursor() throws {
    let screen = try promptScreen("\u{1b}[1m›\u{1b}[0m first\r\n  second\r\n\r\n  ? for shortcuts\u{1b}[1;5H")
    let line = try #require(PromptMouseLine(screen, agent: .codex))
    #expect(line.rowRange == 0...1)
    #expect(line.offset(row: 3, column: 4) == nil)
    let ghost = try promptScreen("\u{1b}[1m›\u{1b}[0m first\r\n\u{1b}[2m  suggestion\u{1b}[0m\u{1b}[1;5H")
    #expect(try #require(PromptMouseLine(ghost, agent: .codex)).rowRange == 0...0)
}

@MainActor @Test func promptMouseEditingRequiresTheActiveComposer() throws {
    let menu = try promptScreen("Select an option\r\n❯ First")
    #expect(PromptMouseLine(menu, agent: .claude) == nil)
    let prefix = "\u{1b}[1m›\u{1b}[0m "
    let valid = try promptScreen(prefix + "ask me")
    #expect(PromptMouseLine(valid, agent: .codex) != nil)
    for output in ["\u{1b}[2;1m›\u{1b}[0m history", prefix + "history\r\nanswer",
                   prefix + "[Image #1] text", prefix + "text\u{1b}[?1002h"] {
        let screen = try promptScreen(output)
        #expect(PromptMouseLine(screen, agent: .codex) == nil)
    }
    let suggested = try promptScreen(prefix + "ab\u{1b}[2mghost\u{1b}[5G")
    #expect(PromptMouseLine(suggested, agent: .codex)?.offset(row: 0, column: 15) == 2)
}

@MainActor @Test(arguments: [
    // forward and backward drags whose release lands one column further than the highlight
    (9, 17, 18, 0, 51, "фыв  фыв"), (17, 9, 8, 0, 117, "фыв  фыв"),
    // drags that start on the prompt mark or end in the blanks after the text, past the last column or below
    (0, 13, 13, 0, 51, nil), (30, 2, 2, 0, 51, nil), (9, 999, 999, 0, 51, nil), (9, 20, 20, 3, 51, nil),
] as [(Int, Int, Int, Int, Int, String?)])
func deleteUsesTheHighlightWhenTheMouseMovesOnRelease(_ drag: (Int, Int, Int, Int, Int, String?)) throws {
    let codex = try CodexPrompt("\u{1b}[1m›\u{1b}[0m начало фыв  фыв конец")
    defer { codex.close() }
    let (start, end, release, row, key, highlight) = drag
    try codex.drag(from: (start, 0), to: (end, row), release: (release, row))
    let selected = try #require(codex.view.getSelection())
    if let highlight { try #require(selected == highlight) }
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(key)) == nil)
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func deleteErasesAHighlightAcrossRowsOfTheInput() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m first row\r\n  second")
    defer { codex.close() }
    try codex.drag(from: (4, 1), to: (5, 2), release: (5, 2))
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func deleteKeepsTheInputWhenTheHighlightIsNotInIt() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m first row\r\n  second")
    defer { codex.close() }
    // a highlight in the agent output above lets Delete through
    try codex.drag(from: (0, 0), to: (6, 0), release: (6, 0))
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) != nil)
}

@MainActor @Test func deleteErasesTheInputPartOfAHighlightThatStartsInTheOutput() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m first row\r\n  second")
    defer { codex.close() }
    try codex.drag(from: (3, 0), to: (7, 1), release: (7, 1))
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func commandAHighlightsTheInputTextAndDeleteErasesIt() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m first row\r\n  second")
    defer { codex.close() }
    #expect(AppTerminalView.handleTerminalKey(try codex.key("a", modifiers: .command)) == nil)
    #expect(codex.view.getSelection() == "first row\n  second")
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(!codex.view.selectionActive)
    // with a Russian layout the key gives "ф" without ⌘ and "a" with it
    #expect(AppTerminalView.handleTerminalKey(try codex.key("a", ignoringModifiers: "ф", modifiers: .command)) == nil)
    // out of the input ⌘A goes on to select the whole terminal
    let empty = try CodexPrompt("answer text")
    defer { empty.close() }
    #expect(AppTerminalView.handleTerminalKey(try empty.key("a", modifiers: .command)) != nil)
}

@MainActor @Test func commandAHighlightsAnInputWithAPastedImageAndDeleteErasesIt() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m look at [Image #1] here")
    defer { codex.close() }
    #expect(AppTerminalView.handleTerminalKey(try codex.key("a", ignoringModifiers: "ф", modifiers: .command)) == nil)
    #expect(codex.view.getSelection() == "look at [Image #1] here")
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func shiftArrowsStepByCharactersOrWords() throws {
    let screen = try promptScreen("──────────────\r\n❯ alpha, beta_2\r\n  gamma")
    let line = try #require(PromptMouseLine(screen, agent: .claude))
    #expect(line.length == 19)
    #expect(line.step(from: 19, forward: false, unit: .character) == 18)
    #expect(line.step(from: 19, forward: false, unit: .word) == 14)
    #expect(line.step(from: 14, forward: false, unit: .word) == 7)
    #expect(line.step(from: 7, forward: false, unit: .word) == 0)
    #expect(line.step(from: 0, forward: true, unit: .word) == 5)
    #expect(line.step(from: 5, forward: true, unit: .word) == 13)
    #expect(line.step(from: 0, forward: false, unit: .character) == 0)
    #expect(line.step(from: 40, forward: true, unit: .word) == 19)
    // ⌘⇧ to the row edges, a second press goes one row further
    #expect(line.step(from: 9, forward: false, unit: .line) == 0)
    #expect(line.step(from: 9, forward: true, unit: .line) == 13)
    #expect(line.step(from: 13, forward: true, unit: .line) == 19)
    #expect(line.step(from: 14, forward: false, unit: .line) == 0)
    #expect(line.step(from: 16, forward: false, unit: .line) == 14)
    #expect(line.step(from: 9, forward: false, unit: .all) == 0)
    #expect(line.step(from: 9, forward: true, unit: .all) == 19)
}

@MainActor @Test func shiftArrowsHighlightThePromptAndDeleteErasesIt() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m alpha beta gamma")
    defer { codex.close() }
    // the demo shell turns the echo off at start, or the arrows sent to it would show up on the screen
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    for _ in 0..<3 { #expect(AppTerminalView.handleTerminalKey(try codex.arrow(123, [.shift])) == nil) }
    #expect(codex.view.getSelection() == "mma")
    // the screen does not move the cursor here, the view keeps where the arrows took it
    #expect(AppTerminalView.handleTerminalKey(try codex.arrow(123, [.shift, .option])) == nil)
    #expect(codex.view.getSelection() == "gamma")
    #expect(AppTerminalView.handleTerminalKey(try codex.arrow(123, [.shift, .control])) == nil)
    #expect(codex.view.getSelection() == "beta gamma")
    // from the start of "beta" a word forward goes to its end, as ⌥⇧→ in a macOS field
    #expect(AppTerminalView.handleTerminalKey(try codex.arrow(124, [.shift, .option])) == nil)
    #expect(codex.view.getSelection() == " gamma")
    // ⌘⇧← takes the row to its start
    #expect(AppTerminalView.handleTerminalKey(try codex.arrow(123, [.shift, .command])) == nil)
    #expect(codex.view.getSelection() == "alpha beta gamma")
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(!codex.view.selectionActive)
    // a plain arrow ends the highlight and goes on to the agent
    #expect(AppTerminalView.handleTerminalKey(try codex.arrow(123, [.shift])) == nil)
    #expect(AppTerminalView.handleTerminalKey(try codex.arrow(123, [])) != nil)
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func commandAThenDeleteErasesAMultiLineInputAtOnce() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m first row\r\n  second row\r\n  third")
    defer { codex.close() }
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    #expect(AppTerminalView.handleTerminalKey(try codex.key("a", ignoringModifiers: "ф", modifiers: .command)) == nil)
    #expect(codex.view.getSelection() == "first row\n  second row\n  third")
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(!codex.view.selectionActive)
}

/// Агент вывел строки над полем ввода и перерисовал экран: поле теперь ниже.
private func redrawn(_ above: String, input: String) -> String {
    "\u{1b}[H\u{1b}[J" + above + "\r\n\u{1b}[1m›\u{1b}[0m " + input
}

/// Обработчики из главной очереди внутри теста идут, только пока он ждет.
@MainActor private func wait(_ seconds: Double = 0.2) async throws {
    try await Task.sleep(for: .seconds(seconds))
}

@MainActor @Test func outputOfAWorkingAgentKeepsTheInputHighlightAndDeleteErasesIt() async throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m alpha beta gamma")
    defer { codex.close() }
    try await wait(0.3)
    // "beta", мышью
    try codex.drag(from: (8, 1), to: (12, 1), release: (12, 1))
    #expect(codex.view.getSelection() == "beta")
    codex.view.feed(text: redrawn("answer text\r\nmore\r\nand more", input: "alpha beta gamma"))
    // подсветку возвращает обработчик из той же очереди, что делят все тесты
    for _ in 0..<50 where codex.view.getSelection() != "beta" { try await wait(0.1) }
    #expect(codex.view.getSelection() == "beta")
    // поле сдвинулось и снова, а подсветка вернуться еще не успела
    codex.view.feed(text: redrawn("answer text\r\nmore\r\nand more\r\nlast", input: "alpha beta gamma"))
    var sent = ""
    codex.view.onPress = { sent += $0 }
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(sent == String(repeating: "\u{1b}[D", count: 10))
    // курсор дошел до начала выделенного, а поле за это время уехало еще на строку
    codex.view.feed(text: redrawn("answer text\r\nmore\r\nand more\r\nlast\r\none", input: "alpha beta gamma\u{1b}[6;9H"))
    sent = ""
    // очередь главного потока делят все тесты, и за одну паузу обработчик может не успеть
    for _ in 0..<50 where sent.isEmpty { try await wait(0.1) }
    #expect(sent == String(repeating: "\u{1b}[3~", count: 4))
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func aDragDuringTheOutputStillHighlightsTheInput() async throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m alpha beta gamma")
    defer { codex.close() }
    try await wait(0.3)
    codex.view.mouseDown(with: try codex.mouse(.leftMouseDown, (8, 1), clicks: 1))
    codex.view.mouseDragged(with: try codex.mouse(.leftMouseDragged, (10, 1), clicks: 0))
    codex.view.feed(text: redrawn("answer text\r\nmore", input: "alpha beta gamma"))
    codex.view.mouseDragged(with: try codex.mouse(.leftMouseDragged, (12, 2), clicks: 0))
    codex.view.mouseUp(with: try codex.mouse(.leftMouseUp, (12, 2), clicks: 0))
    #expect(codex.view.getSelection() == "beta")
}

@MainActor @Test func aHighlightDoesNotComeBackOnAChangedInputOrAfterTyping() async throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m alpha beta gamma")
    defer { codex.close() }
    try await wait(0.3)
    try codex.drag(from: (8, 1), to: (12, 1), release: (12, 1))
    codex.view.feed(text: redrawn("answer text\r\nmore", input: "other words here"))
    try await wait()
    #expect(!codex.view.selectionActive)
    // выделения больше нет, Delete работает как обычно
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) != nil)
    try codex.drag(from: (8, 2), to: (12, 2), release: (12, 2))
    #expect(codex.view.selectionActive)
    let typed = try codex.key("z", modifiers: [])
    #expect(AppTerminalView.handleTerminalKey(typed) != nil)
    codex.view.keyDown(with: typed)
    try await wait()
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func commandXCutsTheHighlightedInput() async throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m first row\r\n  second")
    defer { codex.close() }
    try await wait(0.3)
    let cut = try codex.key("x", ignoringModifiers: "ч", modifiers: .command)
    // ничего не выделено: сочетание идет дальше
    #expect(AppTerminalView.handleTerminalKey(cut) != nil)
    #expect(AppTerminalView.handleTerminalKey(try codex.key("a", modifiers: .command)) == nil)
    codex.view.feed(text: redrawn("answer text\r\nmore", input: "first row\r\n  second"))
    var sent = ""
    codex.view.onPress = { sent += $0 }
    #expect(AppTerminalView.handleTerminalKey(cut) == nil)
    #expect(codex.view.pasteboard.string(forType: .string) == "first row\nsecond")
    #expect(sent.hasSuffix("\u{1b}[3~"))
    #expect(!codex.view.selectionActive)
}

@MainActor @Test func cutKeepsAnInputWhosePastedTextIsNotOnTheScreen() async throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m look at [Pasted Content 2048 chars] here")
    defer { codex.close() }
    try await wait(0.3)
    #expect(AppTerminalView.handleTerminalKey(try codex.key("a", modifiers: .command)) == nil)
    var sent = ""
    codex.view.onPress = { sent += $0 }
    #expect(AppTerminalView.handleTerminalKey(try codex.key("x", modifiers: .command)) == nil)
    #expect(sent.isEmpty)
    #expect(codex.view.pasteboard.string(forType: .string) == nil)
}

@MainActor @Test func cutJoinsTheRowsTheAgentWrappedItself() throws {
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    let columns = try #require(view.terminalContentSnapshot(region: .viewport)).dimensions.cols
    let long = String(repeating: "a", count: columns - 8)
    let line = try #require(PromptMouseLine(try promptScreen("──────────────\r\n❯ \(long)\r\n  wrapped\r\n  new line"), agent: .claude))
    #expect(line.text(in: 0..<line.length) == long + " wrapped\nnew line")
    #expect(line.text(in: (long.count - 1)..<(long.count + 3)) == "a wr")
}

@MainActor @Test func exitTypedIntoTheInputIsRememberedUntilTheAgentQuits() async throws {
    func enter(_ tab: CodexPrompt) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: tab.window.windowNumber, context: nil, characters: "\r",
                                      charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    }
    // набрано быстрее, чем агент перерисовал поле
    let typed = try CodexPrompt("\u{1b}[1m›\u{1b}[0m ")
    defer { typed.close() }
    for c in "/quit" { #expect(AppTerminalView.handleTerminalKey(try typed.key(String(c), modifiers: [])) != nil) }
    #expect(typed.tab.exitAskedAt == nil)
    #expect(AppTerminalView.handleTerminalKey(try enter(typed)) != nil)
    #expect(typed.tab.exitAskedAt != nil)
    // вставлено или взято из истории: видно только на экране
    let recalled = try CodexPrompt("answer\r\n\u{1b}[1m›\u{1b}[0m /exit")
    defer { recalled.close() }
    #expect(AppTerminalView.handleTerminalKey(try recalled.arrow(126, [])) != nil)
    #expect(AppTerminalView.handleTerminalKey(try enter(recalled)) != nil)
    #expect(recalled.tab.exitAskedAt != nil)
    // процесс завершился: строки "[exit 0]" нет, вкладка закрывается
    recalled.tab.processTerminated(source: recalled.view, exitCode: 0)
    #expect(recalled.tab.exitAskedAt == nil)
    let asking = try CodexPrompt("\u{1b}[1m›\u{1b}[0m how to exit")
    defer { asking.close() }
    #expect(AppTerminalView.handleTerminalKey(try enter(asking)) != nil)
    #expect(asking.tab.exitAskedAt == nil)
}

@MainActor private struct CodexPrompt {
    let tab: TerminalTab
    let window: NSWindow
    var view: AppTerminalView { tab.view }

    init(_ screen: String) throws {
        _ = NSApplication.shared
        tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", agent: .codex,
                                           direct: true, demoScreen: "/dev/null"))
        window = NSWindow(contentRect: tab.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = tab.view
        window.makeFirstResponder(tab.view)
        tab.view.pasteboard = .withUniqueName()
        tab.view.feed(text: screen)
    }

    func close() {
        tab.terminate()
        window.orderOut(nil)
        view.pasteboard.releaseGlobally()
    }

    func mouse(_ type: NSEvent.EventType, _ at: (column: Int, row: Int), clicks: Int) throws -> NSEvent {
        let size = view.caretFrame.size
        let point = NSPoint(x: min((CGFloat(at.column) + 0.3) * size.width, view.bounds.maxX - 1),
                            y: view.bounds.maxY - (CGFloat(at.row) + 0.4) * size.height)
        return try #require(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                               timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                               eventNumber: 1, clickCount: clicks, pressure: 1))
    }

    func drag(from start: (Int, Int), to end: (Int, Int), release: (Int, Int)) throws {
        view.mouseDown(with: try mouse(.leftMouseDown, start, clicks: 1))
        view.mouseDragged(with: try mouse(.leftMouseDragged, end, clicks: 0))
        view.mouseUp(with: try mouse(.leftMouseUp, release, clicks: 0))
    }

    func key(_ character: String, ignoringModifiers: String? = nil, modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: character,
                                      charactersIgnoringModifiers: ignoringModifiers ?? character, isARepeat: false,
                                      keyCode: 0))
    }

    func arrow(_ key: UInt16, _ modifiers: NSEvent.ModifierFlags) throws -> NSEvent {
        let character = key == 123 ? "\u{F702}" : "\u{F703}"
        return try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers.union([.function, .numericPad]),
                                             timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                             characters: character, charactersIgnoringModifiers: character,
                                             isARepeat: false, keyCode: key))
    }

    func delete(_ key: Int) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: "\u{7f}",
                                      charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: UInt16(key)))
    }
}


@Test func theInputEditorCountsLinesCharactersAndRoughTokens() {
    let s = InputEditorModel.stats("Привет\n{\"a\": 1}")
    #expect(s.lines == 2)
    #expect(s.chars == 15)
    // 6 Cyrillic letters are about 3 tokens, 9 Latin and code characters about 2
    #expect(s.tokens == 5)
    #expect(InputEditorModel.stats("").lines == 1)
}

@Test func aTranslatedSelectionLosesTheReplyNote() {
    #expect(InputEditorModel.withoutReplyNote("Fix the padding\n\n(Reply in Russian.)") == "Fix the padding")
    #expect(InputEditorModel.withoutReplyNote("Fix the padding") == "Fix the padding")
}

@MainActor @Test func codexQueuedQuestionTakesShiftLeftBeforePromptSelection() throws {
    let codex = try CodexPrompt("• Queued follow-up inputs\r\n  ? 2 questions\r\n    ⇧← to answer\r\n› draft")
    defer { codex.close() }
    var sent = ""
    codex.view.onPress = { sent += $0 }
    #expect(AppTerminalView.handleTerminalKey(try codex.arrow(123, [.shift])) == nil)
    #expect(sent == "\u{1b}[1;2D")
    #expect(!codex.view.selectionActive)
    let workspace = Workspace()
    workspace.tabs = [codex.tab]
    let id = codex.tab.id.uuidString
    let screen = try #require(workspace.remoteScreen(id, from: nil, to: nil))
    #expect(screen.choice?.options.map(\.key) == ["shift-left"])
    #expect(!screen.lines.contains("› draft"))
    #expect(!RemoteTyping.menu(screen))
}

@MainActor @Test func codexRemoteFolderAccessKeepsBothOptionsAndThePath() throws {
    let lines = ["Folder access", "/tmp/project", "Trust this folder? Codex can read, edit, and run files here.",
                 "› 1. Trust and continue", "  2. Back to Agent Command Center", "enter continue · esc back · ⌃c quit"]
    let codex = try CodexPrompt(lines.joined(separator: "\r\n"))
    defer { codex.close() }
    let workspace = Workspace()
    workspace.tabs = [codex.tab]
    let screen = try #require(workspace.remoteScreen(codex.tab.id.uuidString, from: nil, to: nil))
    let choice = try #require(screen.choice)
    #expect(choice.question.contains("/tmp/project"))
    #expect(choice.options.map(\.label) == ["Trust and continue", "Back to Agent Command Center"])
    #expect(screen.lines.contains("› 1. Trust and continue"))
    #expect(RemoteTyping.menu(screen))
    #expect(workspace.remoteSend(codex.tab.id.uuidString, text: "1", now: false) == .waiting)
    var other = lines
    other[1] = "/tmp/other"
    #expect(CodexInteraction.read(other)?.choice.mark != choice.mark)
}

@MainActor @Test func codexFileClicksUseTheDisplayedProjectPath() throws {
    let snapshot = try promptScreen("• Снимок (\u{1b}[4mbuild/shots/screen.png\u{1b}[24m) и код (src/test.swift:12)")
    let row = try #require(snapshot.rows.first)
    #expect(CodexFiles.clicked(row, at: 1) == nil)
    #expect(CodexFiles.clicked(row, at: 12) == "build/shots/screen.png")
    #expect(CodexFiles.clicked(row, at: 42) == "src/test.swift")
}
