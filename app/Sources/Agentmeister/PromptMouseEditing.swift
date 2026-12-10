import SwiftTerm

/// One visible input row. Arrow keys move by characters, while mouse events use terminal columns.
struct PromptMouseLine: Equatable {
    let row: Int
    /// Row with the prompt mark: a long prompt goes on below it, agent output stays above.
    let top: Int
    let columns: Int
    private let cursor: Int
    private let applicationCursor: Bool
    private let boundaries: [Int]
    private let characters: [Character]

    init?(_ screen: TerminalContentSnapshot, agent: LaunchSpec.Agent) {
        guard screen.inputState.mouseMode == .off,
              let line = screen.rows.first(where: { $0.absoluteRow == screen.cursorRow }),
              !line.isWrapped, line.cells.count >= 2, screen.cursorColumn >= 2,
              screen.cursorColumn <= line.cells.count,
              let top = Self.composerTop(line, screen, agent: agent) else { return nil }
        let cells = line.cells
        let last = cells.lastIndex { !$0.isBlank && $0.text != " " } ?? 1
        let end = max(screen.cursorColumn, last + cells[last].width)
        var stops = [2]
        var text: [Character] = []
        var col = 2
        while col < end {
            let cell = cells[col]
            // Dim text after the caret can be a suggestion that the agent has not inserted.
            if col >= screen.cursorColumn && cell.attribute.style.contains(.dim) { break }
            let glyph = cell.isBlank ? " " : cell.text
            guard cell.width > 0, col + cell.width <= cells.count,
                  glyph.count == 1, let character = glyph.first else { return nil }
            text.append(character)
            col += cell.width
            stops.append(col)
        }
        guard let cursor = stops.firstIndex(of: screen.cursorColumn) else { return nil }
        // Agents edit collapsed pastes and attachments as a unit.
        guard !String(text).contains(#/\[(?i:image|pasted)[^\]]*\]/#) else { return nil }
        self.cursor = cursor
        row = screen.cursorRow
        self.top = top
        columns = screen.dimensions.cols
        applicationCursor = screen.inputState.applicationCursor
        boundaries = stops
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
            case .agy: return nil
            }
            guard blank(prefix), let above = screen.rows.first(where: { $0.absoluteRow == row.absoluteRow - 1 }) else {
                return nil
            }
            row = above
        }
        return nil
    }

    private static func blank(_ cell: TerminalCellSnapshot) -> Bool {
        cell.isBlank || cell.text == " " || cell.text == "\u{a0}"
    }

    /// Character offset at a column of the row. The prompt mark and the gap after it count as the row start.
    func offset(at column: Int) -> Int? {
        guard column >= 0, column < columns else { return nil }
        return boundaries.lastIndex(where: { $0 <= max(column, 2) })
    }

    /// Characters a drag or a double click highlighted. The highlight may also cover the prompt mark, blanks after
    /// the text and blank rows next to it; those parts are not in the input.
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
        let text = Self.trimmed(String(characters[range])[...])
        // Claude Code draws a border right under the input
        let parts = selected.split(separator: "\n").map { Self.trimmed($0) }.filter { !$0.allSatisfy { $0 == "─" } }
        guard !text.isEmpty, parts.count == 1 else { return nil }
        return parts[0] == text || range.lowerBound == 0 && Self.trimmed(parts[0], mark: true) == text ? range : nil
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

    /// Characters in the row up to the end of the text or the cursor.
    var length: Int { characters.count }

    func movement(to offset: Int) -> String {
        let arrow = (applicationCursor ? "\u{1b}O" : "\u{1b}[") + (offset < cursor ? "D" : "C")
        return String(repeating: arrow, count: abs(offset - cursor))
    }
}
