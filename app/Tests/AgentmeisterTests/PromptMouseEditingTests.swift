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
        tab.view.feed(text: screen)
    }

    func close() {
        tab.terminate()
        window.orderOut(nil)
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
