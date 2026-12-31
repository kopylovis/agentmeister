import AppKit
import SwiftTerm
import Testing
@testable import Agentmeister

private let rule = String(repeating: "─", count: 40)
private let claudeField = [rule, "❯ draft", rule, "  Opus 5.5 · 31%"]
private let claudeQuestion = [rule, " Bash command", "   rm -rf build", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"]

private func find(_ lines: [String], _ agent: LaunchSpec.Agent, cursor: Int = 0) -> (Range<Int>, Bool)? {
    PinnedInput.find(lines, agent: agent, cursor: cursor).map { ($0.range, $0.question) }
}

@Test func pinnedInputFindsTheClaudeFieldAndQuestion() throws {
    // пустые строки под полем в полосу не идут
    let field = try #require(find(["⏺ Done", ""] + claudeField + ["", ""], .claude))
    #expect(field == (2..<6, false))
    let question = try #require(find(["⏺ Bash(rm -rf build)", ""] + claudeQuestion, .claude))
    #expect(question == (2..<11, true))
    #expect(find(["⏺ Done", "", "text"], .claude) == nil)
    #expect(find([], .claude) == nil)
    #expect(find(["⏺ Done"] + claudeField, .agy) == nil)
}

@Test func pinnedInputFindsTheCodexFieldAndQuestion() throws {
    #expect(try #require(find(["• Ran tests", "", "› Ask Codex", "", "  gpt-5.5"], .codex)) == (2..<5, false))
    // черновик длиннее восьми строк: "›" ищем от курсора
    let long = ["• Ran tests", "", "› one"] + Array(repeating: "  more", count: 12) + ["", "  gpt-5.5"]
    #expect(try #require(find(long, .codex, cursor: 14)) == (2..<17, false))
    // курсор в выводе: поля нет
    #expect(find(["• Ran tests", "output"] + Array(repeating: "output", count: 12), .codex, cursor: 5) == nil)
    let ask = ["• Running the build", "  wrapped line", "", "  Would you like to run the following command?", "", "  $ make", "",
               "› 1. Yes, proceed (y)", "  2. No (esc)", "", "  Press enter to confirm or esc to cancel"]
    #expect(try #require(find(ask, .codex)) == (3..<11, true))
}

@MainActor private func scrolled(_ tail: [String], rows: Int = 80) -> TerminalView {
    let view = TerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.feed(text: ((0..<rows).map { "line \($0)" } + tail).joined(separator: "\r\n"))
    return view
}

@MainActor @Test func pinnedInputShowsOnlyAboveTheEnd() throws {
    let view = scrolled(claudeField)
    #expect(PinnedInput.read(view, agent: .claude) == nil)
    view.scroll(toPosition: 0.5)
    let input = try #require(PinnedInput.read(view, agent: .claude))
    #expect(input.rows.map(\.text) == claudeField)
    #expect(!input.question)
    // полоса начинается там же, где поле стоит без прокрутки: последние четыре строки экрана
    let rows = try #require(view.terminalContentSnapshot(region: .viewport)).dimensions.rows
    #expect(input.size.height == 400 - CGFloat(rows - 4) * input.cell.height + TerminalTab.terminalBottomInset)
    view.scroll(toPosition: 1)
    #expect(PinnedInput.read(view, agent: .claude) == nil)
}

@MainActor @Test func pinnedInputWaitsWhileTheFieldIsStillVisible() throws {
    // под полем три пустые строки: прокрутка на две строки его не прячет, на четыре прячет
    let view = scrolled(claudeField + ["", "", ""])
    let top = 80 + 7 - (try #require(view.terminalContentSnapshot(region: .viewport)).dimensions.rows)
    view.scrollTo(row: top - 2)
    #expect(PinnedInput.read(view, agent: .claude) == nil)
    view.scrollTo(row: top - 4)
    #expect(PinnedInput.read(view, agent: .claude) != nil)
}

@MainActor @Test func pinnedInputKeepsTheEndOfALongQuestion() throws {
    let detail = (0..<20).map { "   step \($0)" }
    let view = scrolled([rule, " Bash command"] + detail + Array(claudeQuestion.dropFirst(3)))
    view.scroll(toPosition: 0.3)
    let input = try #require(PinnedInput.read(view, agent: .claude))
    let rows = try #require(view.terminalContentSnapshot(region: .viewport)).dimensions.rows
    #expect(input.question)
    #expect(input.rows.count == Int(Double(rows) * PinnedInput.maxShare))
    #expect(input.rows.last?.text == " Esc to cancel")
}

@MainActor @Test func pinnedInputDrawsBlocksByEighths() {
    let cell = NSRect(x: 8, y: 16, width: 8, height: 16)
    #expect(PinnedInputView.block(0x2588, cell) == cell)
    #expect(PinnedInputView.block(0x2584, cell) == NSRect(x: 8, y: 24, width: 8, height: 8))
    #expect(PinnedInputView.block(0x258C, cell) == NSRect(x: 8, y: 16, width: 4, height: 16))
    #expect(PinnedInputView.block(0x258F, cell) == NSRect(x: 8, y: 16, width: 1, height: 16))
    #expect(PinnedInputView.block(0x2591, cell) == nil)
}

/// Вкладка с полем Claude Code, прокрученная вверх. Полоса появляется от самой прокрутки, без опроса вида.
@MainActor private func pinnedTab() async throws -> (tab: TerminalTab, window: NSWindow) {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", direct: true, demoScreen: "/dev/null"))
    let window = NSWindow(contentRect: tab.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = tab.view
    tab.view.feed(text: ((0..<200).map { "line \($0)" } + claudeField).joined(separator: "\r\n"))
    #expect(tab.pinnedInput.input == nil)
    tab.view.scroll(toPosition: 0.5)
    try await settle { tab.pinnedInput.input != nil }
    #expect(tab.pinnedInput.input?.rows.map(\.text) == claudeField)
    return (tab, window)
}

@MainActor private func settle(_ done: () -> Bool) async throws {
    for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) }
}

@MainActor @Test func pinnedInputClickGoesToTheField() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    let bar = PinnedInputView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
    bar.tab = tab
    tab.view.addSubview(bar)
    let point = bar.convert(NSPoint(x: 40, y: 40), to: nil)
    let click = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
    bar.mouseUp(with: click)
    #expect(tab.view.scrollPosition == 1)
    #expect(tab.pinnedInput.input == nil)
    #expect(window.firstResponder === tab.view)
}

@MainActor @Test func pinnedInputLeavesWhenYouType() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    tab.view.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0))
    try await settle { tab.pinnedInput.input == nil }
    #expect(tab.view.scrollPosition == 1)
    #expect(tab.pinnedInput.input == nil)
}

@MainActor @Test func pinnedInputHidesWhileSearching() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    tab.finding = true
    tab.refreshPinnedInput()
    #expect(tab.pinnedInput.input == nil)
    tab.finding = false
    tab.refreshPinnedInput()
    #expect(tab.pinnedInput.input != nil)
}

@MainActor @Test func pinnedInputCanBeTurnedOff() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    tab.refreshPinnedInput(enabled: false)
    #expect(tab.pinnedInput.input == nil)
    tab.refreshPinnedInput(enabled: true)
    #expect(tab.pinnedInput.input != nil)
}
