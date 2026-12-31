import AppKit
import SwiftTerm
import SwiftUI

/// Строка чужого экрана: номер строки терминала, текст, раскраска и фон во всю ширину.
struct RemoteLine: Equatable {
    var row: Int
    var text: String
    var runs: [RemoteScreen.Run]
    var fill: String?
}

/// История над снимком экрана. Mac присылает только видимый экран, поэтому строки, которые с него ушли, остаются здесь,
/// а более старые догружаются кусками. Порядок держат номера строк терминала.
struct RemoteMacScrollback {
    /// Больше строк текст в окне не держит: старый верх отбрасывается и при нужде догрузится снова.
    static let limit = 4000

    private var history: [RemoteLine] = []
    private var screen: [RemoteLine] = []
    /// С какой строки терминала нужна следующая история: все до нее уже есть или его показывает экран.
    private var top: Int?

    var lines: [RemoteLine] { history + screen }
    var first: Int? { history.first?.row ?? screen.first?.row }

    static func lines(_ s: RemoteScreen) -> [RemoteLine] {
        // без номеров строк (старый Mac) истории нет, показываем только экран
        s.lines.indices.map { i in
            RemoteLine(row: i < s.rows.count ? s.rows[i] : i, text: s.lines[i], runs: i < s.runs.count ? s.runs[i] : [],
                       fill: i < s.fills.count ? s.fills[i] : nil)
        }
    }

    /// Строки [from, to), которые ушли с экрана с прошлого снимка и не попали ни в один. nil: дыры нет.
    /// Дыра больше предела (связи долго не было) не догружается целиком: история начнется заново.
    func gap(before next: RemoteScreen) -> Range<Int>? {
        guard let top, let start = next.rows.first, start > top, start - top <= Self.limit else { return nil }
        return top..<start
    }

    mutating func append(_ chunk: RemoteScreen) {
        guard let top, chunk.rows.count == chunk.lines.count else { return }
        // верх куска тот Mac срезал под предел сообщения: выше осталась бы дыра. Начинаем с того, что пришло, остальное
        // догрузится прокруткой
        if let start = chunk.rows.first, start > top { history = [] }
        history += Self.lines(chunk).filter { $0.row >= top }
        self.top = (chunk.rows.last ?? top - 1) + 1
    }

    mutating func show(_ next: RemoteScreen) {
        let fresh = Self.lines(next)
        guard let start = next.rows.first else {
            // пустой экран (только что очистили) или Mac без номеров: истории под него нет
            history = []
            screen = fresh
            top = nil
            return
        }
        if let top, start < top {
            // экран вернулся выше: /clear, перерисовка или смена ширины. Строки с этого места уже другие
            history.removeAll { $0.row >= start }
        } else if let top, start - top > Self.limit {
            history = []
        }
        if history.count > Self.limit { history.removeFirst(history.count - Self.limit) }
        screen = fresh
        top = start
    }

    /// Кусок выше первой строки. false: пока он шел, история сменилась, и кусок уже не подходит.
    mutating func prepend(_ chunk: RemoteScreen, before row: Int) -> Bool {
        guard first == row, chunk.rows.count == chunk.lines.count else { return false }
        let older = Self.lines(chunk).filter { $0.row < row }
        guard !older.isEmpty else { return false }
        history = older + history
        return true
    }
}

/// Раскраска строк в цвета темы терминала этого Mac.
@MainActor
struct RemoteMacPaint {
    let theme: TerminalThemes.Resolved
    let font: NSFont
    let bold: NSFont
    /// Сколько знаков помещается в ширину окна: длиннее линейки обрезаются, а не переносятся.
    var columns: Int

    static func font(bold: Bool) -> NSFont {
        let size = TerminalPrefs.size
        let base = TerminalPrefs.fontName == "SF Mono" ? nil : NSFont(name: TerminalPrefs.fontName, size: size)
        let plain = base ?? .monospacedSystemFont(ofSize: size, weight: .regular)
        guard bold else { return plain }
        return base == nil ? .monospacedSystemFont(ofSize: size, weight: .bold) : NSFontManager.shared.convert(plain, toHaveTrait: .boldFontMask)
    }

    /// "a<0-255>" из палитры терминала или "#rrggbb".
    func color(_ s: String) -> NSColor? {
        if s.hasPrefix("#") { return TerminalThemes.color(s) }
        guard s.hasPrefix("a"), let n = Int(s.dropFirst()), (0...255).contains(n) else { return nil }
        if n < 16 {
            guard n < theme.ansi.count else { return nil }
            let c = theme.ansi[n]
            return NSColor(srgbRed: CGFloat(c.red) / 65535, green: CGFloat(c.green) / 65535, blue: CGFloat(c.blue) / 65535, alpha: 1)
        }
        if n >= 232 {
            let v = CGFloat(8 + (n - 232) * 10) / 255
            return NSColor(srgbRed: v, green: v, blue: v, alpha: 1)
        }
        // куб 6×6×6 палитры xterm
        func level(_ i: Int) -> CGFloat { i == 0 ? 0 : CGFloat(55 + i * 40) / 255 }
        let i = n - 16
        return NSColor(srgbRed: level(i / 36), green: level(i / 6 % 6), blue: level(i % 6), alpha: 1)
    }

    /// Линейка во всю ширину чужого терминала в узком окне переносилась бы на вторую строку.
    nonisolated static func isRule(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        return t.count > 8 && t.unicodeScalars.allSatisfy { ("\u{2500}"..."\u{259F}").contains($0) || $0 == " " }
    }

    /// На том Mac своя тема: белый текст темной темы на светлом окне и темный фон diff под черным текстом не прочитать.
    /// Такой цвет заменяется цветом текста темы, а если и он сливается, белым или черным.
    func readable(_ fg: NSColor, on bg: NSColor) -> NSColor {
        func low(_ c: NSColor) -> Bool { Self.contrast(c, bg) < 1.8 }
        guard low(fg) else { return fg }
        guard low(theme.foreground) else { return theme.foreground }
        return Self.contrast(.white, bg) > Self.contrast(.black, bg) ? .white : .black
    }

    /// Контраст по WCAG 2, от 1 до 21.
    static func contrast(_ a: NSColor, _ b: NSColor) -> Double {
        func luminance(_ c: NSColor) -> Double {
            guard let s = c.usingColorSpace(.sRGB) else { return 0 }
            func lin(_ v: CGFloat) -> Double { v <= 0.03928 ? Double(v) / 12.92 : pow((Double(v) + 0.055) / 1.055, 2.4) }
            return 0.2126 * lin(s.redComponent) + 0.7152 * lin(s.greenComponent) + 0.0722 * lin(s.blueComponent)
        }
        let x = luminance(a), y = luminance(b)
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    /// Знаки, которых нет в шрифте терминала и которые macOS взяла бы из Apple Color Emoji: "✳" из анимации Claude Code
    /// становился зеленым смайликом. Им и соседним кадрам анимации ставим шрифт, где они обычный текст. Настоящие эмодзи
    /// и знаки с U+FE0F остаются цветными.
    static func symbols(_ text: String, font: NSFont) -> [(NSRange, NSFont)] {
        guard text.unicodeScalars.contains(where: { $0.value >= 0x2100 }) else { return [] }
        var out: [(NSRange, NSFont)] = []
        var at = 0
        let scalars = Array(text.unicodeScalars)
        for (i, u) in scalars.enumerated() {
            let length = u.value > 0xFFFF ? 2 : 1
            defer { at += length }
            let p = u.properties
            guard u.value >= 0x2100, !p.isEmojiPresentation, p.isEmoji || (0x2700...0x27BF).contains(u.value),
                  !(i + 1 < scalars.count && scalars[i + 1].value == 0xFE0F), !has(font, u) else { continue }
            for name in ["Menlo-Regular", "STIXTwoMath-Regular", "AppleSymbols"] {
                guard let symbol = NSFont(name: name, size: font.pointSize), has(symbol, u) else { continue }
                out.append((NSRange(location: at, length: length), symbol))
                break
            }
        }
        return out
    }

    private static func has(_ font: NSFont, _ u: Unicode.Scalar) -> Bool { font.coveredCharacterSet.contains(u) }

    func attributed(_ line: RemoteLine) -> NSMutableAttributedString {
        let cut = columns > 0 && Self.isRule(line.text) && line.text.count > columns
        // ⏺ у Claude Code NSTextView рисует цветным эмодзи; ● той же длины, и отрезки раскраски не сдвигаются
        let text = (cut ? String(line.text.prefix(columns)) : line.text).replacingOccurrences(of: "\u{23FA}", with: "\u{25CF}")
        let fill = line.fill.flatMap(color), back = fill ?? theme.background
        let out = NSMutableAttributedString(string: text + "\n", attributes: [.font: font, .foregroundColor: readable(theme.foreground, on: back)])
        let length = (text as NSString).length
        for r in line.runs where r.start < length {
            let range = NSRange(location: r.start, length: min(r.length, length - r.start))
            var fg = readable(r.color.flatMap(color) ?? theme.foreground, on: back)
            if r.flags & 2 != 0 { fg = fg.withAlphaComponent(0.6) }
            out.addAttribute(.foregroundColor, value: fg, range: range)
            if r.flags & 1 != 0 { out.addAttribute(.font, value: bold, range: range) }
            if r.flags & 4 != 0 { out.addAttribute(.obliqueness, value: 0.15, range: range) }
        }
        // после раскраски: жирный отрезок поставил бы свой шрифт
        for (range, symbol) in Self.symbols(text, font: font) { out.addAttribute(.font, value: symbol, range: range) }
        for link in RemoteLinks.all(text, line.runs) { out.addAttribute(.link, value: link.url, range: link.range) }
        if let fill {
            out.addAttribute(RemoteTextView.fillKey, value: fill, range: NSRange(location: 0, length: out.length))
        }
        return out
    }
}

/// Текст чужого экрана: выделяется, копируется и ищется, но не правится.
final class RemoteTextView: NSTextView {
    static let fillKey = NSAttributedString.Key("agentmeister.lineFill")
    var onLink: (URL) -> Void = { _ in }

    /// После клика по тексту печатают дальше: набор и Esc идут в поле запроса, как в терминале. Себе текст оставляет
    /// прокрутку и сочетания с ⌘.
    override func keyDown(with event: NSEvent) {
        let scrolling: Set<UInt16> = [115, 116, 119, 121]  // Home, Page Up, End, Page Down
        guard !event.modifierFlags.contains(.command), !scrolling.contains(event.keyCode),
              let field = RemotePromptField.Field.current, let window, field.window === window else { return super.keyDown(with: event) }
        window.makeFirstResponder(field)
        field.keyDown(with: event)
    }

    /// Ссылка открывается через proxy того Mac. Системный браузер, куда ее отдал бы NSTextView, пошел бы мимо.
    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL { onLink(url) }
    }

    /// Фон строки во всю ширину, как подложка diff в терминале. Обычный backgroundColor кончался бы с текстом.
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let manager = layoutManager, let container = textContainer, let storage = textStorage, storage.length > 0 else { return }
        let origin = textContainerOrigin
        let glyphs = manager.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let chars = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        storage.enumerateAttribute(Self.fillKey, in: chars) { value, range, _ in
            guard let color = value as? NSColor else { return }
            color.setFill()
            manager.enumerateLineFragments(forGlyphRange: manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)) { line, _, _, _, _ in
                NSRect(x: 0, y: line.minY + origin.y, width: self.bounds.width, height: line.height).fill()
            }
        }
    }
}

struct RemoteScreenView: NSViewRepresentable {
    let lines: [RemoteLine]
    let dark: Bool
    /// Тема и шрифт из настроек: когда они меняются, текст красится заново.
    let style: String
    let canLoadEarlier: Bool
    let find: RemoteMacFind
    let prompts: RemoteMacPrompts
    var onLink: (URL) -> Void = { _ in }
    let onTop: () -> Void

    @MainActor
    final class Coordinator: NSObject {
        var shown: [RemoteLine] = []
        /// Длина каждой показанной строки в тексте вместе с переводом строки.
        var lengths: [Int] = []
        var style = ""
        var columns = 0
        var onTop: () -> Void = {}
        var canLoadEarlier = false
        /// Экран держится низа, пока его не увели вверх.
        var follow = true
        var updating = false
        weak var scroll: NSScrollView?
        weak var prompts: RemoteMacPrompts?
        /// Нарисовать заново в нынешнюю ширину.
        var render: () -> Void = {}

        /// Ширина меняет, где обрезать линейки. При первом показе она вообще приходит только после updateNSView.
        @objc func resized() { render() }

        @objc func scrolled() {
            guard !updating, let scroll, let view = scroll.documentView else { return }
            let clip = scroll.contentView.bounds
            follow = clip.maxY >= view.bounds.height - 24
            prompts?.moved()
            if clip.minY < 200, canLoadEarlier, view.bounds.height > clip.height { onTop() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// Полоса с запросом смотрит, что у верхнего края, и просит встать на строку.
    private func connect(_ prompts: RemoteMacPrompts, _ c: Coordinator) {
        c.prompts = prompts
        prompts.edge = { [weak c] in c?.edge() }
        prompts.first = { [weak c] in c?.shown.first?.row }
        prompts.reveal = { [weak c] row in c?.reveal(row) }
        prompts.toBottom = { [weak c] in c?.scroll?.documentView?.scroll(NSPoint(x: 0, y: CGFloat.greatestFiniteMagnitude)) }
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        // TextKit 1: фон строк рисуется по его раскладке
        let storage = NSTextStorage(), manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.allowsNonContiguousLayout = false
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let view = RemoteTextView(frame: .zero, textContainer: container)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        // цвет у ссылки тот, что пришел с того Mac
        view.linkTextAttributes = [.cursor: NSCursor.pointingHand, .underlineStyle: NSUnderlineStyle.single.rawValue]
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainerInset = NSSize(width: 10, height: 12)
        scroll.documentView = view
        find.view = view
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.contentView.postsFrameChangedNotifications = true
        context.coordinator.scroll = scroll
        connect(prompts, context.coordinator)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.resized),
                                               name: NSView.frameDidChangeNotification, object: scroll.contentView)
        NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.scrolled),
                                               name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        if c.prompts !== prompts { connect(prompts, c) }
        (scroll.documentView as? RemoteTextView)?.onLink = onLink
        c.onTop = onTop
        c.canLoadEarlier = canLoadEarlier
        c.render = { [weak scroll, weak c] in
            if let scroll, let c { render(scroll, c) }
        }
        render(scroll, c)
    }

    private func render(_ scroll: NSScrollView, _ c: Coordinator) {
        // без ширины раскладывать нечего, размер придет следом
        guard !c.updating, scroll.contentSize.width > 0 else { return }
        guard let view = scroll.documentView as? RemoteTextView, let storage = view.textStorage else { return }
        var paint = RemoteMacPaint(theme: TerminalThemes.resolve(TerminalPrefs.colors, windowDark: dark),
                                   font: RemoteMacPaint.font(bold: false), bold: RemoteMacPaint.font(bold: true), columns: 0)
        let cell = ("0" as NSString).size(withAttributes: [.font: paint.font]).width
        paint.columns = max(0, Int((scroll.contentSize.width - 2 * view.textContainerInset.width - 10) / max(1, cell)))
        let restyle = c.style != style || c.columns != paint.columns
        guard restyle || c.shown != lines else {
            // окно стало ниже или выше: низ остается низом
            if c.follow { view.scrollToEndOfDocument(nil) }
            return
        }
        c.updating = true
        defer { c.updating = false }
        view.selectedTextAttributes = [.backgroundColor: paint.theme.selection ?? .selectedTextBackgroundColor]
        let edit = restyle ? RemoteScreenEdit(head: 0, tail: 0) : RemoteScreenEdit(from: c.shown, to: lines)
        // высота того, что ниже места правки, не меняется: по ней держим прочитанное на месте, когда история пришла сверху
        let grewOnTop = !restyle && edit.head == 0 && edit.tail == c.shown.count && lines.count > c.shown.count
        let fromBottom = view.bounds.height - scroll.contentView.bounds.minY
        let start = c.lengths.prefix(edit.head).reduce(0, +)
        let end = storage.length - c.lengths.suffix(edit.tail).reduce(0, +)
        let fresh = lines[edit.head..<(lines.count - edit.tail)].map(paint.attributed)
        let block = NSMutableAttributedString()
        fresh.forEach(block.append)
        storage.replaceCharacters(in: NSRange(location: start, length: end - start), with: block)
        c.lengths = Array(c.lengths.prefix(edit.head)) + fresh.map(\.length) + Array(c.lengths.suffix(edit.tail))
        c.shown = lines
        c.style = style
        c.columns = paint.columns
        if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
        view.sizeToFit()
        find.textChanged(end: end, delta: block.length - (end - start))
        if c.follow {
            view.scrollToEndOfDocument(nil)
        } else if grewOnTop {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: view.bounds.height - fromBottom))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        // вне обновления вида: полоса меняет свое состояние
        DispatchQueue.main.async { [weak prompts] in
            prompts?.arrive()
            prompts?.moved()
        }
        // экран того Mac ниже этого окна: прокручивать нечего, и до истории было бы не добраться
        if c.canLoadEarlier, view.bounds.height < scroll.contentSize.height * 1.5 {
            DispatchQueue.main.async { [onTop = c.onTop] in onTop() }
        }
    }
}

extension RemoteScreenView.Coordinator {
    private var text: RemoteTextView? { scroll?.documentView as? RemoteTextView }

    /// Строка экрана на высоте [y] от верха окна и высота ее ряда.
    private func line(at y: CGFloat) -> (index: Int, height: CGFloat)? {
        guard let scroll, let view = text, let manager = view.layoutManager, let container = view.textContainer,
              manager.numberOfGlyphs > 0, !shown.isEmpty else { return nil }
        let point = NSPoint(x: 0, y: max(0, scroll.contentView.bounds.minY + y - view.textContainerOrigin.y))
        let glyph = manager.glyphIndex(for: point, in: container)
        let char = manager.characterIndexForGlyph(at: glyph)
        var end = 0
        for (i, length) in lengths.enumerated() {
            end += length
            if char < end { return (i, manager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).height) }
        }
        return (shown.count - 1, 0)
    }

    func edge() -> RemoteMacPrompts.Edge? {
        guard let top = line(at: 1) else { return nil }
        // закрыта та строка, чья середина под полосой
        let covered = line(at: TerminalTab.stickyHeight - top.height / 2) ?? top
        return .init(top: shown[top.index].row, covered: shown[covered.index].row)
    }

    /// Строка встает первой, под полосу, а ответ начинается под ней.
    func reveal(_ row: Int) {
        guard let view = text, let manager = view.layoutManager, !shown.isEmpty else { return }
        let i = shown.lastIndex { $0.row <= row } ?? 0
        let char = lengths.prefix(i).reduce(0, +)
        let rect = manager.lineFragmentRect(forGlyphAt: manager.glyphIndexForCharacter(at: char), effectiveRange: nil)
        follow = false
        view.scroll(NSPoint(x: 0, y: i == 0 ? 0 : rect.minY + view.textContainerOrigin.y))
    }
}

/// Какие строки поменялись между двумя снимками: сколько совпало сверху и снизу. Остальное заменяется, а выделение и
/// прокрутка в совпавшем тексте остаются на месте.
struct RemoteScreenEdit: Equatable {
    var head: Int
    var tail: Int

    init(head: Int, tail: Int) {
        self.head = head
        self.tail = tail
    }

    init(from old: [RemoteLine], to new: [RemoteLine]) {
        let limit = min(old.count, new.count)
        var head = 0
        while head < limit, old[head] == new[head] { head += 1 }
        var tail = 0
        while tail < limit - head, old[old.count - 1 - tail] == new[new.count - 1 - tail] { tail += 1 }
        self.init(head: head, tail: tail)
    }
}
