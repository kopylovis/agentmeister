import AppKit
import SwiftTerm
import SwiftUI

/// Поле ввода агента, закрепленное внизу терминала, пока вкладка прокручена вверх. На месте поля может стоять вопрос
/// (разрешение, план, выбор варианта), тогда закреплен он. Это живая копия строк экрана: печать, мышь и файл, брошенный
/// на полосу, попадают в сам терминал. Набор прокрутку не сбивает (AppTerminalView.holdingPlace), Enter возвращает к
/// концу вывода. В полноэкранном режиме агент держит поле внизу сам, и полосы нет.
struct PinnedInput: Equatable {
    let rows: [TerminalContentRowSnapshot]
    let question: Bool
    let palette: [SwiftTerm.Color]
    let foreground: SwiftTerm.Color?
    let background: SwiftTerm.Color?
    let cell: CGSize
    /// Курсор терминала в этих строках. nil: его здесь нет или агент рисует свой.
    var cursor: Cursor?
    struct Cursor: Equatable { let row: Int, column: Int }
    /// Верхняя строка ввода среди закрепленных, у длинного черновика она бывает выше них. nil: править мышью нечего.
    var inputRow: Int?
    /// Выделенное во вводе, строки считаются от верхней строки ввода.
    var selection: [PromptMouseLine.Span] = []
    /// Размер полосы: от верха первой закрепленной строки до низа контейнера и от левого края до полосы прокрутки.
    let size: CGSize

    /// Первая строка сама черта (Claude Code): вторая черта над ней не нужна.
    var ruled: Bool { rows.first.map { RemoteMacPaint.isRule($0.text) } ?? false }

    /// Больше этой доли экрана полоса не занимает: от длинного черновика и вопроса с диффом остается низ, где
    /// курсор и варианты ответа.
    static let maxShare = 0.4
    /// Сколько строк над экраном искать верх вопроса: столько же смотрит RemoteInput.dialogStart.
    static let reach = 80

    /// Где в строках живого экрана поле ввода или вопрос на его месте. nil: ни того ни другого (агент запускается,
    /// открыта переписка по Ctrl+O). `cursor` это номер строки с курсором.
    static func find(_ lines: [String], agent: LaunchSpec.Agent, cursor: Int) -> (range: Range<Int>, question: Bool)? {
        guard let last = lines.lastIndex(where: { !blank($0) }), !RemoteInput.transcript(lines) else { return nil }
        let end = last + 1
        switch agent {
        case .claude:
            let start = RemoteInput.composerStart(lines, agent: "claude")
            if start < end { return (start..<end, false) }
            guard RemoteInput.dialogChoice(lines) != nil, let top = RemoteInput.dialogStart(lines) else { return nil }
            return (top..<end, true)
        case .codex:
            if CodexInteraction.read(lines)?.expanded == true { return (codexQuestion(lines, end: end)..<end, true) }
            // "›" бывает и у выбранной строки списка команд под полем, а у длинного черновика стоит выше последних
            // строк: само поле ищем от курсора
            let start = RemoteInput.composerStart(lines, agent: "codex")
            if let draft = codexDraft(lines, cursor: cursor), draft < start { return (draft..<end, false) }
            return start < end ? (start..<end, false) : nil
        case .agy, .ori:
            return nil
        }
    }

    private static func blank(_ s: String) -> Bool { s.allSatisfy(\.isWhitespace) }

    /// Верх вопроса Codex. Черты над ним нет: идем от вариантов вверх до строки ответа ("•") и отступаем от ее абзаца.
    private static func codexQuestion(_ lines: [String], end: Int) -> Int {
        var top = 0
        for i in stride(from: end - 1, through: 0, by: -1) where lines[i].hasPrefix("•") {
            // "• Queued follow-up inputs" начинает сам вопрос
            if lines[i].hasSuffix("Queued follow-up inputs") { return i }
            top = lines[i..<end].firstIndex(where: blank) ?? i
            break
        }
        while top < end - 1, blank(lines[top]) { top += 1 }
        return top
    }

    private static func codexDraft(_ lines: [String], cursor: Int) -> Int? {
        guard lines.indices.contains(cursor) else { return nil }
        for i in stride(from: cursor, through: max(0, cursor - 80), by: -1) {
            if lines[i].hasPrefix("›") { return i }
            guard blank(lines[i]) || lines[i].hasPrefix("  ") else { return nil }
        }
        return nil
    }

    /// Живой экран со строками над ним: верх вопроса с большим диффом и длинного черновика бывает уже в прокрутке.
    @MainActor
    static func live(_ view: TerminalView, _ viewport: TerminalContentSnapshot) -> TerminalContentSnapshot? {
        view.terminalContentSnapshot(region: .rows((viewport.liveTopRow - reach)..<(viewport.liveTopRow + viewport.dimensions.rows)))
    }

    /// Полоса для терминала в его нынешней прокрутке. nil: низ поля и так на экране.
    @MainActor
    static func read(_ view: TerminalView, agent: LaunchSpec.Agent) -> PinnedInput? {
        // дешевая проверка первой: у нижнего края терминал не копируем
        guard view.canScroll, view.scrollPosition < 1,
              let viewport = view.terminalContentSnapshot(region: .viewport), viewport.bufferKind == .normal else { return nil }
        let count = viewport.dimensions.rows
        let top = viewport.liveTopRow
        guard top > viewport.capturedRange.lowerBound,
              let live = live(view, viewport),
              let first = live.rows.first?.absoluteRow, first <= top,
              let found = find(live.rows.map(\.text), agent: agent, cursor: live.cursorRow - first) else { return nil }
        // под полем бывают пустые строки: пока прокрутка меньше них, поле еще видно целиком
        guard first + found.range.upperBound > viewport.capturedRange.lowerBound + count else { return nil }
        var cell = view.caretFrame.size
        // на широком знаке курсор занимает две ячейки: строка из таких не влезла бы в терминал
        if cell.width * CGFloat(viewport.dimensions.cols) > view.getOptimalFrameSize().width { cell.width /= 2 }
        guard cell.width > 0, cell.height > 0 else { return nil }
        let limit = max(4, Int(Double(count) * maxShare))
        let cursor = live.cursorRow - first
        // список команд под полем бывает выше полосы: строка с курсором остается на экране, лишнее уходит снизу
        var start = max(found.range.lowerBound, found.range.upperBound - limit)
        if !found.question, found.range.contains(cursor), cursor < start { start = max(found.range.lowerBound, cursor - 1) }
        let rows = Array(live.rows[start..<min(start + limit, found.range.upperBound)])
        let shown = (view as? AppTerminalView)?.core.cursorVisible == true && cursor >= start && cursor < start + rows.count
        // текст занимает cols ячеек, правее место полосы прокрутки: ее не закрываем
        let scroller = max(0, view.getOptimalFrameSize().width - cell.width * CGFloat(viewport.dimensions.cols))
        let size = CGSize(width: TerminalTab.terminalLeadingInset + view.bounds.width - scroller,
                          height: view.bounds.height - CGFloat(count - rows.count) * cell.height + TerminalTab.terminalBottomInset)
        let line = found.question ? nil : PromptMouseLine(live, agent: agent, tokens: true)
        return PinnedInput(rows: rows, question: found.question, palette: live.palette, foreground: live.foregroundColor,
                           background: live.backgroundColor, cell: cell,
                           cursor: shown ? Cursor(row: cursor - start, column: live.cursorColumn) : nil,
                           inputRow: line.map { $0.top - first - start },
                           selection: line.flatMap { (view as? AppTerminalView)?.promptSpans(in: $0) } ?? [], size: size)
    }
}

/// Отдельно от PromptModel и TerminalTab: полоса меняется с каждой нажатой клавишей агента.
@MainActor
final class PinnedInputModel: ObservableObject {
    @Published var input: PinnedInput?
    fileprivate var queued = false
    fileprivate var readAt = Date.distantPast
    fileprivate var typedAt = Date.distantPast
    fileprivate var following = false
    fileprivate var misses = 0
    fileprivate var stale = 0
}

extension TerminalTab {
    /// Отступы терминала от краев контейнера (TerminalHost).
    static let terminalLeadingInset: CGFloat = 14
    static let terminalBottomInset: CGFloat = 6

    func refreshPinnedInput(enabled: Bool = TerminalPrefs.pinnedInput) {
        // во время перевода по ⌘⇧T Claude Code в редакторе и экран пуст: полоса остается прежней
        if inputBusy, view.scrollPosition < 1 { return }
        pinnedInput.readAt = Date()
        // совпадение поиска в нижних строках терминал считает видимым и не прокручивает к нему: полоса его закрыла бы
        let next = enabled && !finding && (spec.claudeSession || spec.codexSession) ? PinnedInput.read(view, agent: spec.agent) : nil
        // пока печатают, агент перерисовывает поле, и чтение может застать его наполовину: полоса не мигает
        if next == nil, pinnedInput.input != nil, enabled, !finding, view.scrollPosition < 1,
           Date().timeIntervalSince(pinnedInput.typedAt) < 0.6, pinnedInput.misses < 3 {
            pinnedInput.misses += 1
            return
        }
        pinnedInput.misses = 0
        // ввод изменился, и выделенного в нем больше нет. Одно чтение могло застать поле на середине перерисовки
        let stale = next?.inputRow != nil && view.promptSelected && next?.selection.isEmpty == true
        pinnedInput.stale = stale ? pinnedInput.stale + 1 : 0
        if pinnedInput.stale > 2 { view.dropPromptSelection() }
        guard pinnedInput.input != next else { return }
        pinnedInput.input = next
        // поле снова на экране: выделенное в полосе подсвечивает сам терминал
        if next == nil { view.restorePromptSelection() }
    }

    /// Выделение во вводе изменилось: полоса показывает его сразу.
    func showPinnedSelection() {
        guard let input = pinnedInput.input else { return }
        let spans = input.inputRow == nil ? [] : view.promptSpans(in: nil)
        if input.selection != spans { pinnedInput.input?.selection = spans }
    }

    /// В закрепленное поле печатают: набранное видно сразу, а не на следующем опросе.
    func followPinnedInput() {
        pinnedInput.typedAt = Date()
        guard !pinnedInput.following else { return }
        pinnedInput.following = true
        Task { [weak self] in
            while let self, self.view.scrollPosition < 1, Date().timeIntervalSince(self.pinnedInput.typedAt) < 0.6 {
                self.refreshPinnedInput()
                try? await Task.sleep(for: .milliseconds(30))
            }
            self?.pinnedInput.following = false
        }
    }

    /// Терминал прокрутили: полоса появляется и пропадает сразу, не дожидаясь опроса. Пока она на экране, строки
    /// перечитываются не чаще опроса: трекпад шлет прокрутку на каждый кадр.
    func scrolledTerminal() {
        guard !pinnedInput.queued else { return }
        pinnedInput.queued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pinnedInput.queued = false
            if self.pinnedInput.input != nil, self.view.scrollPosition < 1,
               Date().timeIntervalSince(self.pinnedInput.readAt) < 0.1 { return }
            self.refreshPinnedInput()
        }
    }

    /// К концу вывода, где стоит само поле, с фокусом в нем.
    func scrollToInput() {
        view.leavePlace()
        view.scroll(toPosition: 1)
        view.window?.makeFirstResponder(view)
        refreshPinnedInput()
        Task { await refreshPrompts() }
    }
}

/// Закрепленное поле ввода над нижним краем терминала.
struct PinnedInputBar: View {
    @Environment(\.appLang) private var lang
    let tab: TerminalTab
    @ObservedObject private var model: PinnedInputModel

    init(tab: TerminalTab) {
        self.tab = tab
        _model = ObservedObject(wrappedValue: tab.pinnedInput)
    }

    var body: some View {
        let l = L(lang)
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            if let input = model.input {
                PinnedInputRows(tab: tab, input: input,
                                help: input.question ? l.t("К вопросу агента", "Go to the agent's question")
                                    : l.t("Печатать можно прямо здесь, Enter вернет к концу вывода", "Type right here, Enter goes back to the end of the output"))
                    .frame(width: input.size.width, height: input.size.height)
                    .overlay(alignment: .top) {
                        if !input.ruled {
                            Rectangle().fill(input.question ? Ink.amber : Ink.hairline).frame(height: 1).allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .top) {
                        // тень только вверх, на вывод: shadow() дала бы ступеньку и справа, у полосы прокрутки
                        LinearGradient(colors: [.clear, .black.opacity(0.18)], startPoint: .top, endPoint: .bottom)
                            .frame(height: 8)
                            .offset(y: -8)
                            .allowsHitTesting(false)
                    }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .clipped()
        .task(id: tab.id) {
            while !Task.isCancelled {
                if tab.terminalVisible { tab.refreshPinnedInput() }
                try? await Task.sleep(for: .milliseconds(NSApp.isActive ? 150 : 600))
            }
        }
    }
}

private struct PinnedInputRows: NSViewRepresentable {
    let tab: TerminalTab
    let input: PinnedInput
    let help: String

    func makeNSView(context: Context) -> PinnedInputView {
        let view = PinnedInputView()
        view.registerForDraggedTypes(tab.view.registeredDraggedTypes)
        return view
    }

    func updateNSView(_ view: PinnedInputView, context: Context) {
        view.tab = tab
        view.toolTip = help
        view.setAccessibilityLabel(help)
        view.font = tab.view.font
        view.input = input
    }
}

/// Строки экрана по той же сетке и теми же цветами, что у терминала под ними.
final class PinnedInputView: NSView {
    weak var tab: TerminalTab?
    var input: PinnedInput? {
        didSet {
            guard input != oldValue else { return }
            needsDisplay = true
            if input?.question != oldValue?.question { window?.invalidateCursorRects(for: self) }
        }
    }
    var font = RemoteMacPaint.font(bold: false) {
        didSet {
            guard font != oldValue else { return }
            bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
            needsDisplay = true
        }
    }
    private var bold = RemoteMacPaint.font(bold: true)

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityValue() -> Any? { input?.rows.map(\.text).joined(separator: "\n") }
    override func accessibilityPerformPress() -> Bool { focus(); return tab != nil }

    override func resetCursorRects() { addCursorRect(bounds, cursor: input?.question == true ? .pointingHand : .iBeam) }
    /// Мышь в поле ставит курсор агента и выделяет, как в самом терминале. Щелчок по вопросу ведет к нему.
    override func mouseDown(with event: NSEvent) {
        previewing = false
        guard let tab, input?.question == false else { return }
        focus()
        if event.clickCount == 1, let url = image(event) {
            previewing = true
            tab.view.showPreview(url)
        } else if let at = place(event) {
            tab.view.pinnedMouseDown(row: at.row, column: at.column, clicks: event.clickCount)
        }
    }
    override func mouseDragged(with event: NSEvent) {
        if !previewing, let at = place(event) { tab?.view.pinnedMouseDragged(row: at.row, column: at.column) }
    }
    override func mouseUp(with event: NSEvent) {
        if input?.question == true {
            if bounds.contains(convert(event.locationInWindow, from: nil)) { focus() }
        } else if !previewing, let at = place(event) {
            tab?.view.pinnedMouseUp(row: at.row, column: at.column)
        }
    }
    private var previewing = false

    /// В поле можно печатать на месте, а от вопроса в полосе бывает только низ: клик ведет к нему целиком.
    private func focus() {
        guard let tab else { return }
        if input?.question == true { tab.scrollToInput() } else { tab.view.window?.makeFirstResponder(tab.view) }
    }

    /// Строка ввода от верхней и столбец под указателем. nil: ввода в полосе нет.
    private func place(_ event: NSEvent) -> (row: Int, column: Double)? {
        guard let input, let top = input.inputRow else { return nil }
        let point = convert(event.locationInWindow, from: nil)
        return (Int((point.y / input.cell.height).rounded(.down)) - top,
                Double((point.x - TerminalTab.terminalLeadingInset) / input.cell.width))
    }

    /// Вставленная картинка под указателем: щелчок по [Image #N] показывает ее, как в терминале.
    private func image(_ event: NSEvent) -> URL? {
        guard let input, let top = input.inputRow, let at = place(event), input.rows.indices.contains(at.row + top) else { return nil }
        let tokens = AppTerminalView.imageTokens(input.rows[at.row + top].cells.map(\.text))
        return tokens.first { at.column >= 0 && $0.columns.contains(Int(at.column)) }.flatMap { tab?.view.pastedImageFile($0.number) }
    }
    /// Прокрутка над полосой крутит терминал под ней.
    override func scrollWheel(with event: NSEvent) { tab?.view.scrollWheel(with: event) }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { tab?.view.draggingEntered(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { tab?.view.draggingUpdated(sender) ?? [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { tab?.view.performDragOperation(sender) ?? false }

    override func draw(_ dirtyRect: NSRect) {
        guard let input else { return }
        let back = Self.color(input.background) ?? .textBackgroundColor
        let front = Self.color(input.foreground) ?? .textColor
        back.setFill()
        bounds.fill()
        for (index, row) in input.rows.enumerated() {
            let selected = input.selection.first { $0.row + (input.inputRow ?? 0) == index }?.columns
            for (column, cell) in row.cells.enumerated() where cell.width > 0 {
                let rect = NSRect(x: TerminalTab.terminalLeadingInset + CGFloat(column) * input.cell.width,
                                  y: CGFloat(index) * input.cell.height,
                                  width: CGFloat(cell.width) * input.cell.width, height: input.cell.height)
                if index == 0, input.question, input.ruled {
                    // черта над вопросом желтая: он ждет ответа
                    _ = Self.fill(cell.text, rect, NSColor(Ink.amber))
                } else {
                    draw(cell, in: rect, input: input, front: front, back: back, selected: selected?.contains(column) == true)
                }
            }
        }
        drawCursor(input)
    }

    /// Курсор терминала в том виде, что выбран в Настройках, без мигания.
    private func drawCursor(_ input: PinnedInput) {
        guard let cursor = input.cursor, let view = tab?.view else { return }
        var rect = NSRect(x: TerminalTab.terminalLeadingInset + CGFloat(cursor.column) * input.cell.width,
                          y: CGFloat(cursor.row) * input.cell.height, width: input.cell.width, height: input.cell.height)
        let style = TerminalPrefs.cursor.lowercased()
        if style.contains("bar") {
            rect.size.width = 2
        } else if style.contains("underline") {
            rect = NSRect(x: rect.minX, y: rect.maxY - 2, width: rect.width, height: 2)
        }
        view.caretColor.withAlphaComponent(style.contains("block") ? 0.5 : 1).setFill()
        rect.fill(using: .sourceOver)
    }

    private func draw(_ cell: TerminalCellSnapshot, in rect: NSRect, input: PinnedInput, front: NSColor, back: NSColor,
                      selected: Bool) {
        let style = cell.attribute.style
        var fg = Self.color(cell.attribute.fg, input.palette, bold: style.contains(.bold)) ?? front
        var bg = Self.color(cell.attribute.bg, input.palette, bold: false)
        if style.contains(.inverse) { (fg, bg) = (bg ?? back, fg) }
        if selected, let view = tab?.view { (fg, bg) = (view.selectedTextForegroundColor, view.selectedTextBackgroundColor) }
        if let bg {
            bg.setFill()
            // без щели между соседними ячейками: их края не попадают на целые точки
            NSRect(x: rect.minX, y: rect.minY, width: rect.width + 0.5, height: rect.height).fill()
        }
        guard !cell.isBlank, cell.text != " ", !style.contains(.invisible) else { return }
        if style.contains(.dim) { fg = fg.blended(withFraction: 0.5, of: bg ?? back) ?? fg }
        if Self.fill(cell.text, rect, fg) { return }
        var used = style.contains(.bold) ? bold : font
        if let symbol = RemoteMacPaint.symbols(cell.text, font: used).first?.1 { used = symbol }
        var attributes: [NSAttributedString.Key: Any] = [.font: used, .foregroundColor: fg]
        if style.contains(.underline) { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if style.contains(.crossedOut) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if style.contains(.italic) { attributes[.obliqueness] = 0.15 }
        // базовая линия у обычного и запасного шрифта одна
        let baseline = rect.maxY - ceil(font.leading - font.descender)
        (cell.text as NSString).draw(at: NSPoint(x: rect.minX, y: baseline - used.ascender), withAttributes: attributes)
    }

    /// Черты и полоски из блоков рисуем сами: знаки шрифта оставили бы между ячейками щели.
    private static func fill(_ text: String, _ r: NSRect, _ color: NSColor) -> Bool {
        guard text.unicodeScalars.count == 1, let code = text.unicodeScalars.first?.value,
              let part = block(code, r) else { return false }
        color.setFill()
        part.fill()
        return true
    }

    /// Закрашенная часть ячейки у знаков "─", "━", "│" и блоков U+2580...U+258F. nil: знак рисует шрифт.
    static func block(_ code: UInt32, _ r: NSRect) -> NSRect? {
        switch code {
        case 0x2500: return NSRect(x: r.minX, y: r.midY.rounded(.down), width: r.width, height: 1)
        case 0x2501: return NSRect(x: r.minX, y: r.midY.rounded(.down) - 1, width: r.width, height: 2)
        case 0x2502: return NSRect(x: r.midX.rounded(.down), y: r.minY, width: 1, height: r.height)
        case 0x2580: return NSRect(x: r.minX, y: r.minY, width: r.width, height: r.height / 2)
        case 0x2581...0x2588:  // от ▁ до █, снизу вверх по восьмой
            let height = r.height * CGFloat(code - 0x2580) / 8
            return NSRect(x: r.minX, y: r.maxY - height, width: r.width, height: height)
        case 0x2589...0x258F:  // от ▉ до ▏, слева
            return NSRect(x: r.minX, y: r.minY, width: r.width * CGFloat(0x2590 - code) / 8, height: r.height)
        default: return nil
        }
    }

    private static func color(_ c: SwiftTerm.Color?) -> NSColor? {
        c.map { NSColor(srgbRed: CGFloat($0.red) / 65535, green: CGFloat($0.green) / 65535, blue: CGFloat($0.blue) / 65535, alpha: 1) }
    }

    /// nil: цвет текста или фона темы.
    private static func color(_ c: Attribute.Color, _ palette: [SwiftTerm.Color], bold: Bool) -> NSColor? {
        switch c {
        case .ansi256(let code):
            // жирный текст первых восьми цветов терминал рисует их яркой парой
            let n = Int(code) + (bold && code < 8 ? 8 : 0)
            return palette.indices.contains(n) ? color(palette[n]) : nil
        case .trueColor(let r, let g, let b):
            return NSColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1)
        default:
            return nil
        }
    }
}
