import SwiftTerm

/// The visible input rows of the agent's composer. Arrow keys move by characters, while mouse events use terminal
/// columns. Left and right arrows in Claude Code and Codex cross the row ends: a wrap point (the blank there) and a
/// line break are one character each, so the rows are counted as text with one separator between them.
struct PromptMouseLine: Equatable {
    /// Row with the prompt mark: a long prompt goes on below it, agent output stays above.
    let top: Int
    let columns: Int
    /// Во вводе есть свернутая вставка или картинка: на экране не весь его текст.
    let hasTokens: Bool
    private let cursor: Int
    private let applicationCursor: Bool
    private let rows: [Row]
    /// Input text, rows joined by "\n".
    private let characters: [Character]

    private struct Row: Equatable {
        let row: Int
        /// Offset of the row's first character in the input.
        let start: Int
        /// Columns where characters of the row start, and the column after the last one.
        let stops: [Int]
    }

    /// `tokens` пускает ввод со свернутыми вставками и картинками. Агент правит такой токен как один символ, поэтому
    /// клики и частичное удаление по нему промахнутся, а выделение всего ввода и его удаление нет: лишние стрелки
    /// упрутся в начало, лишние Delete в конец.
    init?(_ screen: TerminalContentSnapshot, agent: LaunchSpec.Agent, tokens: Bool = false) {
        guard screen.inputState.mouseMode == .off,
              let line = screen.rows.first(where: { $0.absoluteRow == screen.cursorRow }),
              line.cells.count >= 2, screen.cursorColumn >= 2, screen.cursorColumn <= line.cells.count,
              let top = Self.composerTop(line, screen, agent: agent),
              let bottom = Self.composerBottom(line, screen, agent: agent) else { return nil }
        var rows: [Row] = []
        var text: [Character] = []
        var cursor: Int?
        for number in top...bottom {
            guard let row = screen.rows.first(where: { $0.absoluteRow == number }), !row.isWrapped else { return nil }
            let before = text.count
            if !rows.isEmpty { text.append("\n") }
            let cells = row.cells
            let caret = number == screen.cursorRow ? screen.cursorColumn : nil
            let last = cells.indices.dropFirst(2).last { !Self.blank(cells[$0]) }
            let end = max(caret ?? 2, last.map { $0 + cells[$0].width } ?? 2)
            var stops = [2]
            var col = 2
            var ghost = false
            while col < end {
                let cell = cells[col]
                // Dim text after the caret can be a suggestion that the agent has not inserted.
                if cell.attribute.style.contains(.dim), caret.map({ col >= $0 }) ?? (number > screen.cursorRow) {
                    ghost = true
                    break
                }
                let glyph = cell.isBlank ? " " : cell.text
                guard cell.width > 0, col + cell.width <= cells.count,
                      glyph.count == 1, let character = glyph.first else { return nil }
                text.append(character)
                col += cell.width
                stops.append(col)
            }
            // a suggestion below the cursor: the input ended on the rows above
            if ghost && number > screen.cursorRow {
                text.removeSubrange(before...)
                break
            }
            if let caret {
                guard let index = stops.firstIndex(of: caret) else { return nil }
                cursor = text.count - (stops.count - 1) + index
            }
            rows.append(Row(row: number, start: text.count - (stops.count - 1), stops: stops))
            if ghost { break }
        }
        // Agents edit collapsed pastes and attachments as a unit.
        let collapsed = String(text).contains(#/\[(?i:image|pasted)[^\]]*\]/#)
        guard let cursor, tokens || !collapsed else { return nil }
        hasTokens = collapsed
        self.cursor = cursor
        self.top = top
        self.rows = rows
        columns = screen.dimensions.cols
        applicationCursor = screen.inputState.applicationCursor
        characters = text
    }

    /// The cursor row opens the composer, or continues it: a long or multi-line prompt goes on in rows indented
    /// by two blanks under the prompt mark. The row with the mark, nil when the cursor is not in the composer.
    private static func composerTop(_ line: TerminalContentRowSnapshot, _ screen: TerminalContentSnapshot,
                                    agent: LaunchSpec.Agent) -> Int? {
        var row = line
        for _ in 0..<64 {
            guard row.cells.count >= 2, blank(row.cells[1]) else { return nil }
            let prefix = row.cells[0]
            switch agent {
            case .claude:
                if prefix.text == "❯" {
                    let opens = prefix.attribute.bg == .defaultColor
                        && screen.rows.first { $0.absoluteRow == row.absoluteRow - 1 }?.text.hasPrefix("────") == true
                    return opens ? row.absoluteRow : nil
                }
            case .codex:
                if prefix.text == "›" {
                    let opens = prefix.attribute.style.contains(.bold) && !prefix.attribute.style.contains(.dim)
                        && prefix.attribute.fg != .ansi256(code: 1)
                    return opens ? row.absoluteRow : nil
                }
            case .agy, .ori: return nil
            }
            guard blank(prefix), let above = screen.rows.first(where: { $0.absoluteRow == row.absoluteRow - 1 }) else {
                return nil
            }
            row = above
        }
        return nil
    }

    /// The last input row. Claude Code closes the composer with a border, and every row above it is input, empty
    /// lines too. Codex has no border and prints hints under the input, so its input ends at the first empty row.
    private static func composerBottom(_ line: TerminalContentRowSnapshot, _ screen: TerminalContentSnapshot,
                                       agent: LaunchSpec.Agent) -> Int? {
        var last = line.absoluteRow
        for _ in 0..<64 {
            guard let below = screen.rows.first(where: { $0.absoluteRow == last + 1 }) else { break }
            if agent == .claude, below.text.hasPrefix("────") { return last }
            guard below.cells.count >= 2, blank(below.cells[0]), blank(below.cells[1]) else { break }
            if agent == .codex, below.cells.allSatisfy(blank) { return last }
            last += 1
        }
        // Claude Code input whose border is out of view: only the rows up to the cursor are surely input
        return agent == .claude ? line.absoluteRow : last
    }

    private static func blank(_ cell: TerminalCellSnapshot) -> Bool {
        cell.isBlank || cell.text == " " || cell.text == "\u{a0}"
    }

    /// Composer rows on screen, the first and the last.
    var rowRange: ClosedRange<Int> { rows[0].row...rows[rows.count - 1].row }

    /// Character offset at a column of a composer row. The prompt mark and the gap after it count as the row start.
    func offset(row: Int, column: Int) -> Int? {
        guard column >= 0, column < columns, let line = rows.first(where: { $0.row == row }),
              let index = line.stops.lastIndex(where: { $0 <= max(column, 2) }) else { return nil }
        return line.start + index
    }

    /// Character offset nearest to a fractional column of a composer row, as a click in a text field puts the caret:
    /// a click on the right half of a character goes after it.
    func caretOffset(row: Int, column: Double) -> Int? {
        guard column >= 0, column < Double(columns), let line = rows.first(where: { $0.row == row }) else { return nil }
        let x = max(column, 2)
        guard var index = line.stops.lastIndex(where: { Double($0) <= x }) else { return nil }
        if index + 1 < line.stops.count,
           x - Double(line.stops[index]) > Double(line.stops[index + 1] - line.stops[index]) / 2 { index += 1 }
        return line.start + index
    }

    /// Characters a drag or a double click highlighted. The highlight may also cover the prompt mark, the indent of
    /// the rows, blanks after the text and blank rows next to it; those parts are not in the input. A highlight that
    /// takes the input from its start may begin above it, in the output or on the rule over the composer, and one that
    /// takes it to its end may go on below, over the border and the hints: only the input part of it is the selection.
    func selection(from start: Int, to end: Int, word: Bool, selected: String) -> Range<Int>? {
        guard !selected.isEmpty else { return nil }
        if word {
            let length = selected.count
            for lower in max(0, start - length + 1)...start {
                let upper = lower + length
                if upper <= characters.count, lower <= end, end < upper,
                   String(characters[lower..<upper]) == selected { return lower..<upper }
            }
            return nil
        }
        let range = min(start, end)..<max(start, end)
        let text = Self.parts(String(characters[range])[...])
        let parts = Self.parts(selected[...])
        guard !text.isEmpty, parts.count >= text.count else { return nil }
        let fromStart = range.lowerBound == 0, toEnd = range.upperBound == characters.count
        for before in 0...(parts.count - text.count) {
            if before > 0, !fromStart { break }
            if parts.count - before - text.count > 0, !toEnd { continue }
            var slice = Array(parts[before..<(before + text.count)])
            if fromStart { slice[0] = Self.trimmed(slice[0], mark: true) }
            if slice == text { return range }
        }
        return nil
    }

    /// Rows of a text with blanks around them trimmed, empty rows left out.
    private static func parts(_ text: Substring) -> [Substring] {
        text.split(separator: "\n").map { trimmed($0) }.filter { !$0.isEmpty }
    }

    private static func trimmed(_ text: Substring, mark: Bool = false) -> Substring {
        var text = text
        let space: (Character) -> Bool = { $0 == " " || $0 == "\u{a0}" || $0 == "\t" }
        while let c = text.first, space(c) { text.removeFirst() }
        if mark, let c = text.first, c == "❯" || c == "›" {
            text.removeFirst()
            while let c = text.first, space(c) { text.removeFirst() }
        }
        while let c = text.last, space(c) { text.removeLast() }
        return text
    }

    /// Characters in the input up to the end of the text or the cursor.
    var length: Int { characters.count }

    /// Row and column where the cursor stands at an offset.
    func position(of offset: Int) -> (row: Int, column: Int)? {
        guard let line = rows.last(where: { $0.start <= offset }), offset - line.start < line.stops.count else {
            return nil
        }
        return (line.row, line.stops[offset - line.start])
    }

    /// Стрелки, которые переводят курсор агента из `start` (по умолчанию где он на экране) в `offset`.
    func movement(from start: Int? = nil, to offset: Int) -> String {
        let from = start ?? cursor
        let arrow = (applicationCursor ? "\u{1b}O" : "\u{1b}[") + (offset < from ? "D" : "C")
        return String(repeating: arrow, count: abs(offset - from))
    }

    /// Где стоит курсор агента.
    var caret: Int { cursor }

    /// Тот же текст ввода, разложенный по строкам так же. Курсор может стоять в другом месте, а сам ввод выше или
    /// ниже: пока агент работает, его вывод двигает поле по экрану.
    func sameInput(as other: PromptMouseLine) -> Bool {
        characters == other.characters && columns == other.columns
            && rows.map(\.start) == other.rows.map(\.start) && rows.map(\.stops) == other.rows.map(\.stops)
    }

    /// Строка ввода (от верхней) и столбец, где стоит курсор на этом месте. От положения поля на экране не зависит.
    func place(of offset: Int) -> (line: Int, column: Int)? {
        position(of: offset).map { ($0.row - top, $0.column) }
    }

    /// Текст куска ввода для буфера обмена. Ряды экрана, которые агент перенес сам, склеиваются пробелом: перенос
    /// его, если первое слово следующего ряда в этот уже не влезло бы.
    func text(in range: Range<Int>) -> String {
        var text = characters
        for (row, next) in zip(rows, rows.dropFirst()) where range.contains(next.start - 1) {
            let word = characters[next.start..<(next.start + next.stops.count - 1)].prefix { $0 != " " && $0 != "\u{a0}" }
            guard !word.isEmpty, let end = row.stops.last, row.stops.count > 1 else { continue }
            if end + 1 + (next.stops[word.count] - next.stops[0]) > columns - 2 { text[next.start - 1] = " " }
        }
        return String(text[range]).replacingOccurrences(of: "\u{a0}", with: " ")
    }

    enum StepUnit { case character, word, line, all }

    /// Столбцы куска ввода в одной его строке. `row` считается от верхней строки ввода.
    struct Span: Equatable { let row: Int, columns: Range<Int> }

    func spans(of range: Range<Int>) -> [Span] {
        rows.compactMap { row in
            let lower = max(range.lowerBound, row.start), upper = min(range.upperBound, row.start + row.stops.count - 1)
            return lower < upper ? Span(row: row.row - top, columns: row.stops[lower - row.start]..<row.stops[upper - row.start]) : nil
        }
    }

    /// Что выделяет двойной щелчок: слово, пробелы подряд или один знак.
    func word(at offset: Int) -> Range<Int> {
        guard characters.indices.contains(offset), characters[offset] != "\n" else { return offset..<offset }
        let same: (Character) -> Bool
        if Self.inWord(characters[offset]) {
            same = Self.inWord
        } else if characters[offset].isWhitespace {
            same = { $0.isWhitespace && $0 != "\n" }
        } else {
            return offset..<(offset + 1)
        }
        var range = offset..<(offset + 1)
        while range.lowerBound > 0, same(characters[range.lowerBound - 1]) { range = (range.lowerBound - 1)..<range.upperBound }
        while range.upperBound < characters.count, same(characters[range.upperBound]) { range = range.lowerBound..<(range.upperBound + 1) }
        return range
    }

    /// Строка ввода на экране, в которой стоит это место: ее выделяет тройной щелчок.
    func row(at offset: Int) -> Range<Int> {
        guard let row = rows.last(where: { $0.start <= offset }) else { return offset..<offset }
        return row.start..<(row.start + row.stops.count - 1)
    }

    private static func inWord(_ c: Character) -> Bool { c.isLetter || c.isNumber || c == "_" }

    /// Следующая граница при выделении стрелками, как в полях macOS: символ (⇧), слово (⌥⇧ или ⌃⇧, слово это
    /// буквы, цифры и _), строка (⌘⇧←→: до ее начала или конца, повторное нажатие тянет на строку дальше) или весь
    /// ввод (⌘⇧↑↓). Строка это ряд ввода на экране, перенос тоже ее заканчивает.
    func step(from offset: Int, forward: Bool, unit: StepUnit) -> Int {
        let offset = min(max(offset, 0), characters.count)
        switch unit {
        case .character:
            return min(max(offset + (forward ? 1 : -1), 0), characters.count)
        case .all:
            return forward ? characters.count : 0
        case .line:
            if forward {
                var i = offset
                if i < characters.count, characters[i] == "\n" { i += 1 }
                while i < characters.count, characters[i] != "\n" { i += 1 }
                return i
            }
            var i = offset
            if i > 0, characters[i - 1] == "\n" { i -= 1 }
            while i > 0, characters[i - 1] != "\n" { i -= 1 }
            return i
        case .word:
            let inWord = Self.inWord
            var i = offset
            if forward {
                while i < characters.count, !inWord(characters[i]) { i += 1 }
                while i < characters.count, inWord(characters[i]) { i += 1 }
            } else {
                while i > 0, !inWord(characters[i - 1]) { i -= 1 }
                while i > 0, inWord(characters[i - 1]) { i -= 1 }
            }
            return i
        }
    }
}
