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

@MainActor @Test func pinnedInputKeepsTheGridWithTheCursorOnAWideCharacter() throws {
    let view = scrolled([rule, "❯ 界界", rule])
    let width = view.caretFrame.width
    view.feed(text: "\u{1b}[1A\r\u{1b}[2C")
    view.scroll(toPosition: 0.5)
    #expect(try #require(PinnedInput.read(view, agent: .claude)).cell.width == width)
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
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        if type == .leftMouseDown { bar.mouseDown(with: event) } else { bar.mouseUp(with: event) }
    }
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

/// Поле с курсором после первой буквы черновика, как его держит агент.
@MainActor private func editedTab(_ draft: [String] = ["❯ draft two_words"], codex: Bool = false) async throws -> (tab: TerminalTab, window: NSWindow) {
    let field = codex ? draft + ["", "  gpt-5.5"] : [rule] + draft + [rule, "  Opus 5.5 · 31%"]
    let (tab, window) = try await pinnedTab(field, codex: codex, cursorUp: draft.count + 1)
    tab.view.pasteboard = .withUniqueName()
    window.makeFirstResponder(tab.view)
    // оболочка демо выключает эхо не сразу, иначе отправленные стрелки попали бы на экран
    try await Task.sleep(for: .milliseconds(300))
    return (tab, window)
}

@MainActor private func close(_ tab: TerminalTab, _ window: NSWindow) {
    tab.terminate()
    window.orderOut(nil)
    tab.view.pasteboard.releaseGlobally()
}

@MainActor private func arrow(_ window: NSWindow, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags, _ type: NSEvent.EventType = .keyDown) throws -> NSEvent {
    let text = code == 123 ? "\u{F702}" : "\u{F703}"
    return try #require(NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers.union([.function, .numericPad]), timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
}

/// Полоса в окне и мышь по ней: строка полосы и столбец.
@MainActor private func bar(_ tab: TerminalTab) throws -> PinnedInputView {
    let input = try #require(tab.pinnedInput.input)
    let bar = PinnedInputView(frame: NSRect(origin: .zero, size: input.size))
    bar.tab = tab
    bar.input = input
    tab.view.addSubview(bar)
    return bar
}

@MainActor private func mouse(_ bar: PinnedInputView, _ type: NSEvent.EventType, _ column: Double, _ row: Int, clicks: Int = 1) throws {
    let cell = try #require(bar.input).cell
    let window = try #require(bar.window)
    let point = NSPoint(x: TerminalTab.terminalLeadingInset + column * cell.width, y: (CGFloat(row) + 0.5) * cell.height)
    let event = try #require(NSEvent.mouseEvent(with: type, location: bar.convert(point, to: nil), modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
    switch type {
    case .leftMouseDown: bar.mouseDown(with: event)
    case .leftMouseDragged: bar.mouseDragged(with: event)
    default: bar.mouseUp(with: event)
    }
}

@MainActor @Test func pinnedInputKeepsThePlaceOnKeyReleasesAndCommandKeys() async throws {
    let (tab, window) = try await editedTab(["\u{1b}[1m›\u{1b}[0m draft"], codex: true)
    defer { close(tab, window) }
    let row = tab.view.core.topRow
    // Codex просит сообщать и об отпускании клавиш
    tab.view.feed(text: "\u{1b}[>3u")
    for (code, modifiers) in [(123, []), (124, [.control]), (123, [.command])] as [(UInt16, NSEvent.ModifierFlags)] {
        if let event = AppTerminalView.handleTerminalKey(try arrow(window, code, modifiers)) { tab.view.keyDown(with: event) }
        #expect(tab.view.core.topRow == row)
        // клавишу отпускают уже в другом проходе цикла событий
        try await Task.sleep(for: .milliseconds(30))
        if let event = AppTerminalView.handleTerminalRelease(try arrow(window, code, modifiers, .keyUp)) { tab.view.keyUp(with: event) }
        #expect(tab.view.core.topRow == row)
        try await Task.sleep(for: .milliseconds(30))
    }
    // без удержания отпускание уводит к концу вывода: проверка не пустая
    tab.view.keyDown(with: try arrow(window, 123, []))
    #expect(tab.view.scrollPosition == 1)
}

@MainActor @Test func pinnedInputSelectsWithShiftArrows() async throws {
    let (tab, window) = try await editedTab()
    defer { close(tab, window) }
    let row = tab.view.core.topRow
    #expect(tab.pinnedInput.input?.inputRow == 1)
    for _ in 0..<2 { #expect(AppTerminalView.handleTerminalKey(try arrow(window, 124, .shift)) == nil) }
    #expect(tab.pinnedInput.input?.selection == [.init(row: 0, columns: 3..<5)])
    #expect(AppTerminalView.handleTerminalKey(try arrow(window, 124, [.shift, .option])) == nil)
    #expect(tab.pinnedInput.input?.selection == [.init(row: 0, columns: 3..<7)])
    #expect(AppTerminalView.handleTerminalKey(try arrow(window, 124, [.shift, .command])) == nil)
    #expect(tab.pinnedInput.input?.selection == [.init(row: 0, columns: 3..<17)])
    tab.view.copy(tab)
    #expect(tab.view.pasteboard.string(forType: .string) == "raft two_words")
    #expect(tab.view.core.topRow == row)
    // выделенное переживает опрос, а другая клавиша его снимает
    tab.refreshPinnedInput()
    #expect(tab.pinnedInput.input?.selection.isEmpty == false)
    try press(tab, window, "a", 0)
    #expect(tab.pinnedInput.input?.selection == [])
    #expect(tab.view.core.topRow == row)
}

@MainActor @Test func pinnedInputSelectsWithTheMouse() async throws {
    let (tab, window) = try await editedTab(["❯ draft two_words", "  next"])
    defer { close(tab, window) }
    let row = tab.view.core.topRow
    let bar = try bar(tab)
    try mouse(bar, .leftMouseDown, 8.1, 1)
    try mouse(bar, .leftMouseDragged, 4.1, 2)
    try mouse(bar, .leftMouseUp, 4.1, 2)
    #expect(tab.pinnedInput.input?.selection == [.init(row: 0, columns: 8..<17), .init(row: 1, columns: 2..<4)])
    #expect(AppTerminalView.handleTerminalKey(try arrow(window, 124, .command)) != nil)
    try mouse(bar, .leftMouseDown, 10, 1, clicks: 2)
    try mouse(bar, .leftMouseUp, 10, 1, clicks: 2)
    #expect(tab.pinnedInput.input?.selection == [.init(row: 0, columns: 8..<17)])
    // Delete стирает выделенное: сначала курсор к его началу, с первой буквы до шестой
    var sent = ""
    tab.view.onPress = { sent += $0 }
    try press(tab, window, "\u{7f}", 51)
    #expect(sent == String(repeating: "\u{1b}[C", count: 5))
    #expect(tab.pinnedInput.input?.selection == [])
    try mouse(bar, .leftMouseDown, 4, 2, clicks: 3)
    try mouse(bar, .leftMouseUp, 4, 2, clicks: 3)
    #expect(tab.pinnedInput.input?.selection == [.init(row: 1, columns: 2..<6)])
    #expect(tab.view.core.topRow == row)
}

@MainActor @Test func pinnedInputClickMovesTheCursor() async throws {
    let (tab, window) = try await editedTab()
    defer { close(tab, window) }
    let row = tab.view.core.topRow
    let bar = try bar(tab)
    var sent = ""
    tab.view.onPress = { sent += $0 }
    try mouse(bar, .leftMouseDown, 5.1, 1)
    try mouse(bar, .leftMouseUp, 5.1, 1)
    #expect(sent == String(repeating: "\u{1b}[C", count: 2))
    #expect(tab.view.core.topRow == row)
    // под полем, на строке состояния, щелчок курсор не двигает
    sent = ""
    try mouse(bar, .leftMouseDown, 5.1, 3)
    try mouse(bar, .leftMouseUp, 5.1, 3)
    #expect(sent.isEmpty)
}

@MainActor @Test func pinnedInputSelectionGoesBackToTheTerminal() async throws {
    let (tab, window) = try await editedTab()
    defer { close(tab, window) }
    for _ in 0..<4 { _ = AppTerminalView.handleTerminalKey(try arrow(window, 124, .shift)) }
    #expect(!tab.view.selectionActive)
    tab.scrollToInput()
    try await settle { tab.view.selectionActive }
    #expect(tab.view.getSelection() == "raft")
    // ввод изменился, пока вкладка прокручена: выделять больше нечего
    tab.view.scroll(toPosition: 0.5)
    try await settle { tab.pinnedInput.input != nil }
    #expect(tab.pinnedInput.input?.selection == [.init(row: 0, columns: 3..<7)])
    tab.view.feed(text: "\rX")
    tab.view.feed(text: "\r❯ other\u{1b}[K")
    for _ in 0..<4 { tab.refreshPinnedInput() }
    #expect(!tab.view.promptSelected)
}
