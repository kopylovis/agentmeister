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
    // под полем список команд с выбранной строкой
    #expect(try #require(find(["• Ran tests", "", "› /mo", "", "› /model", "  /mode"], .codex, cursor: 2)) == (2..<6, false))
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
@MainActor private func pinnedTab(_ field: [String] = claudeField, codex: Bool = false, cursorUp: Int = 0) async throws -> (tab: TerminalTab, window: NSWindow) {
    _ = NSApplication.shared
    var spec = LaunchSpec(projectName: "test", projectPath: "/tmp", direct: true, demoScreen: "/dev/null")
    if codex { spec.agent = .codex }
    let tab = TerminalTab(spec: spec)
    let window = NSWindow(contentRect: tab.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = tab.view
    tab.view.feed(text: ((0..<200).map { "line \($0)" } + field).joined(separator: "\r\n"))
    if cursorUp > 0 { tab.view.feed(text: "\u{1b}[\(cursorUp)A\r\u{1b}[3C") }
    #expect(tab.pinnedInput.input == nil)
    tab.view.scroll(toPosition: 0.5)
    try await settle { tab.pinnedInput.input != nil }
    if cursorUp == 0 { #expect(tab.pinnedInput.input?.rows.map(\.text) == field) }
    return (tab, window)
}

@MainActor private func settle(_ done: () -> Bool) async throws {
    for _ in 0..<200 where !done() { try await Task.sleep(for: .milliseconds(10)) }
}

@MainActor private func click(_ tab: TerminalTab, _ window: NSWindow) throws {
    let bar = PinnedInputView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
    bar.tab = tab
    bar.input = tab.pinnedInput.input
    tab.view.addSubview(bar)
    let point = bar.convert(NSPoint(x: 40, y: 40), to: nil)
    bar.mouseUp(with: try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
}

/// Клавиша тем же путем, что в приложении: сначала монитор, потом терминал.
@MainActor private func press(_ tab: TerminalTab, _ window: NSWindow, _ text: String, _ code: UInt16) throws {
    window.makeFirstResponder(tab.view)
    let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
    if let event = AppTerminalView.handleTerminalKey(event) { tab.view.keyDown(with: event) }
}

@MainActor @Test func pinnedInputClickStaysInTheField() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    let row = tab.view.core.topRow
    try click(tab, window)
    #expect(tab.view.core.topRow == row && tab.pinnedInput.input != nil)
    #expect(window.firstResponder === tab.view)
}

@MainActor @Test func pinnedInputClickGoesToTheQuestion() async throws {
    let (tab, window) = try await pinnedTab(claudeQuestion)
    defer { tab.terminate(); window.orderOut(nil) }
    try click(tab, window)
    #expect(tab.view.scrollPosition == 1 && tab.pinnedInput.input == nil)
    #expect(window.firstResponder === tab.view)
}

@MainActor @Test func pinnedInputKeepsThePlaceWhileYouType() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    let row = tab.view.core.topRow
    try press(tab, window, "a", 0)
    #expect(tab.view.core.topRow == row)
    try press(tab, window, "\u{7f}", 51)
    #expect(tab.view.core.topRow == row)
    tab.view.insertText("b", replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(tab.view.core.topRow == row)
    // набранное видно сразу, а вывод агента место не сбивает
    tab.view.feed(text: "\u{1b}[2A\r❯ drafted")
    try await settle { tab.pinnedInput.input?.rows.contains { $0.text.contains("drafted") } == true }
    #expect(tab.pinnedInput.input?.rows.contains { $0.text.contains("drafted") } == true)
    #expect(tab.view.core.topRow == row)
}

@MainActor @Test func pinnedInputEnterGoesToTheEnd() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    try press(tab, window, "a", 0)
    try await Task.sleep(for: .milliseconds(20))
    try press(tab, window, "\r", 36)
    #expect(tab.view.scrollPosition == 1)
    try await settle { tab.pinnedInput.input == nil }
    #expect(tab.pinnedInput.input == nil)
}

@MainActor @Test func pinnedInputGoesToTheFieldForDictation() async throws {
    let (tab, window) = try await pinnedTab()
    defer { tab.terminate(); window.orderOut(nil) }
    tab.view.setMarkedText("при", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(tab.view.scrollPosition == 1)
}

@MainActor @Test func pinnedInputKeepsTheCursorAboveALongMenu() async throws {
    let menu = (0..<15).map { "  /command\($0)" }
    let (tab, window) = try await pinnedTab(["› /", ""] + menu, codex: true, cursorUp: 16)
    defer { tab.terminate(); window.orderOut(nil) }
    let input = try #require(tab.pinnedInput.input)
    let cursor = try #require(input.cursor)
    #expect(input.rows[cursor.row].text.hasPrefix("› /"))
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
