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
    #expect(line.offset(at: 0) == nil)
    #expect(line.offset(at: 4) == 2)
    #expect(line.offset(at: 5) == 2)
    #expect(line.offset(at: 6) == 3)
    #expect(line.movement(to: 3) == String(repeating: "\u{1b}[D", count: 7))
    #expect(line.selection(from: 4, to: 2, word: false, selected: "界é") == 2..<4)
    #expect(line.selection(from: 9, to: 9, word: true, selected: "xy") == 8..<10)
    #expect(line.selection(from: 2, to: 4, word: false, selected: "xy") == nil)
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
