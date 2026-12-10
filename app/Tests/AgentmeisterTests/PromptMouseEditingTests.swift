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

@MainActor @Test(arguments: [false, true])
func deleteUsesTheHighlightWhenTheMouseMovesOnRelease(backwards: Bool) throws {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", agent: .codex,
                                          direct: true, demoScreen: "/dev/null"))
    let view = tab.view
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    window.makeFirstResponder(view)
    defer { tab.terminate(); window.orderOut(nil) }
    view.feed(text: "\u{1b}[1m›\u{1b}[0m начало фыв  фыв конец")

    func mouse(_ type: NSEvent.EventType, column: Int, clicks: Int) throws -> NSEvent {
        let size = view.caretFrame.size
        let point = NSPoint(x: (CGFloat(column) + 0.3) * size.width, y: view.bounds.maxY - 0.4 * size.height)
        return try #require(NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: [],
                                               timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                               eventNumber: 1, clickCount: clicks, pressure: 1))
    }

    let (start, end, release, key) = backwards ? (17, 9, 8, 117) : (9, 17, 18, 51)
    view.mouseDown(with: try mouse(.leftMouseDown, column: start, clicks: 1))
    view.mouseDragged(with: try mouse(.leftMouseDragged, column: end, clicks: 0))
    view.mouseUp(with: try mouse(.leftMouseUp, column: release, clicks: 0))
    try #require(view.getSelection() == "фыв  фыв")
    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                              windowNumber: window.windowNumber, context: nil, characters: "\u{7f}",
                                              charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: UInt16(key)))
    #expect(AppTerminalView.handleTerminalKey(event) == nil)
    #expect(!view.selectionActive)
}
