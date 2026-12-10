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
    #expect(line.offset(at: 0) == 0)
    #expect(line.offset(at: 1) == 0)
    #expect(line.offset(at: 4) == 2)
    #expect(line.offset(at: 5) == 2)
    #expect(line.offset(at: 6) == 3)
    #expect(line.movement(to: 3) == String(repeating: "\u{1b}[D", count: 7))
    #expect(line.selection(from: 4, to: 2, word: false, selected: "界é") == 2..<4)
    #expect(line.selection(from: 9, to: 9, word: true, selected: "xy") == 8..<10)
    #expect(line.selection(from: 2, to: 4, word: false, selected: "xy") == nil)
    // the highlight also covers the prompt mark, blanks after the text and the rows around it
    #expect(line.selection(from: 0, to: line.length, word: false, selected: "❯\u{a0}аб界é xy xy  ") == 0..<10)
    #expect(line.selection(from: 8, to: line.length, word: false, selected: "xy\n\n") == 8..<10)
    #expect(line.selection(from: 8, to: line.length, word: false, selected: "xy\n────") == 8..<10)
    #expect(line.selection(from: 8, to: line.length, word: false, selected: "xy\nanswer") == nil)
}

@MainActor @Test func promptMouseEditingWorksOnTheContinuationRowsOfALongPrompt() throws {
    let claude = try promptScreen("──────────────\r\n❯ first row\r\n  second")
    #expect(try #require(PromptMouseLine(claude, agent: .claude)).movement(to: 1) == String(repeating: "\u{1b}[D", count: 5))
    let codex = try promptScreen("\u{1b}[1m›\u{1b}[0m first\r\n\r\n  third")
    #expect(PromptMouseLine(codex, agent: .codex) != nil)
    let output = try promptScreen("answer\r\n  indented")
    #expect(PromptMouseLine(output, agent: .codex) == nil)
    #expect(PromptMouseLine(output, agent: .claude) == nil)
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
    #expect(PromptMouseLine(suggested, agent: .codex)?.offset(at: 15) == 2)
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

@MainActor @Test func deleteKeepsTheInputWhenTheHighlightIsNotOneRowOfIt() throws {
    let codex = try CodexPrompt("answer text\r\n\u{1b}[1m›\u{1b}[0m first row\r\n  second")
    defer { codex.close() }
    // across two rows of a long prompt: Delete does nothing instead of erasing the character before the cursor
    try codex.drag(from: (4, 1), to: (5, 2), release: (5, 2))
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) == nil)
    #expect(codex.view.selectionActive)
    // a highlight in the agent output above lets Delete through
    try codex.drag(from: (0, 0), to: (6, 0), release: (6, 0))
    #expect(AppTerminalView.handleTerminalKey(try codex.delete(51)) != nil)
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

    func delete(_ key: Int) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                      windowNumber: window.windowNumber, context: nil, characters: "\u{7f}",
                                      charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: UInt16(key)))
    }
}
