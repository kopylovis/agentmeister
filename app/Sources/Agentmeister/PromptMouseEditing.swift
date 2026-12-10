import SwiftTerm

/// One visible input row. Arrow keys move by characters, while mouse events use terminal columns.
struct PromptMouseLine: Equatable {
    let row: Int
    let columns: Int
    private let cursor: Int
    private let applicationCursor: Bool
    private let boundaries: [Int]
    private let characters: [Character]

    init?(_ screen: TerminalContentSnapshot, agent: LaunchSpec.Agent) {
        guard screen.inputState.mouseMode == .off, screen.liveTopRow == screen.capturedRange.lowerBound,
              let line = screen.rows.first(where: { $0.absoluteRow == screen.cursorRow }),
              !line.isWrapped, line.cells.count >= 2, screen.cursorColumn >= 2,
              screen.cursorColumn <= line.cells.count else { return nil }
        let cells = line.cells
        let prefix = cells[0]
        switch agent {
        case .claude:
            guard prefix.text == "❯", prefix.attribute.bg == .defaultColor,
                  let border = screen.rows.first(where: { $0.absoluteRow == line.absoluteRow - 1 }),
                  border.text.hasPrefix("────") else { return nil }
        case .codex:
            guard prefix.text == "›", prefix.attribute.style.contains(.bold),
                  !prefix.attribute.style.contains(.dim), prefix.attribute.fg != .ansi256(code: 1) else { return nil }
        case .agy: return nil
        }
        guard cells[1].isBlank || cells[1].text == " " || cells[1].text == "\u{a0}" else { return nil }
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
        columns = screen.dimensions.cols
        applicationCursor = screen.inputState.applicationCursor
        boundaries = stops
        characters = text
    }

    func offset(at column: Int) -> Int? {
        guard column >= 2, column < columns else { return nil }
        return boundaries.lastIndex(where: { $0 <= column })
    }

    func movement(to offset: Int) -> String {
        let arrow = (applicationCursor ? "\u{1b}O" : "\u{1b}[") + (offset < cursor ? "D" : "C")
        return String(repeating: arrow, count: abs(offset - cursor))
    }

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
        return String(characters[range]) == selected ? range : nil
    }
}
