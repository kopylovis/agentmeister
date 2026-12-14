import AppKit

/// Номера строк слева от текста в окне правки ввода (⌘E). Строка это текст до перевода строки: длинная строка,
/// перенесенная по ширине окна, получает один номер, как в редакторах кода. Работает с TextKit 1.
final class LineNumberRuler: NSRulerView {
    private weak var textView: NSTextView?
    private let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    init(textView: NSTextView, scrollView: NSScrollView) {
        self.textView = textView
        super.init(scrollView: scrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 36
        // с macOS 14 вид не обрезает рисование по своим границам, и черта шла бы через все окно
        clipsToBounds = true
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSText.didChangeNotification,
                                               object: textView)
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func refresh() {
        // ширина по числу цифр последнего номера
        if let text = textView?.string {
            let lines = text.utf16.reduce(1) { $0 + ($1 == 0x0A ? 1 : 0) }
            let width = CGFloat(String(lines).count) * 7 + 18
            if abs(ruleThickness - max(36, width)) > 0.5 { ruleThickness = max(36, width) }
        }
        needsDisplay = true
    }

    /// Номер строки, где начинается символ `index`: переводы строки до него плюс один.
    static func line(at index: Int, in text: NSString) -> Int {
        var count = 1
        var i = 0
        let end = min(index, text.length)
        while i < end {
            let found = text.range(of: "\n", range: NSRange(location: i, length: end - i))
            guard found.location != NSNotFound else { break }
            count += 1
            i = found.location + 1
        }
        return count
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        let area = visibleRect
        NSColor.textBackgroundColor.setFill()
        area.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: area.maxX - 1, y: area.minY, width: 1, height: area.height).fill()
        guard let textView, let layout = textView.layoutManager, let container = textView.textContainer else { return }
        let text = textView.string as NSString
        let visible = textView.visibleRect
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let chars = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.tertiaryLabelColor]
        let inset = textView.textContainerOrigin.y
        func draw(_ number: Int, top: CGFloat, height: CGFloat) {
            let label = NSAttributedString(string: "\(number)", attributes: attributes)
            let size = label.size()
            let y = convert(NSPoint(x: 0, y: top + inset), from: textView).y + (height - size.height) / 2
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y))
        }
        var number = Self.line(at: chars.location, in: text)
        // начало первой видимой строки: перенесенный хвост длинной строки номера не получает
        var index = text.lineRange(for: NSRange(location: chars.location, length: 0)).location
        if index < chars.location { index = NSMaxRange(text.lineRange(for: NSRange(location: index, length: 0))); number += 1 }
        while index <= NSMaxRange(chars), index < text.length {
            let glyph = layout.glyphIndexForCharacter(at: index)
            let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            draw(number, top: fragment.minY, height: fragment.height)
            index = NSMaxRange(text.lineRange(for: NSRange(location: index, length: 0)))
            number += 1
        }
        // пустая последняя строка после перевода строки в конце текста
        if text.length == 0 || (index == text.length && text.hasSuffix("\n")) {
            let extra = layout.extraLineFragmentRect
            if extra.height > 0 { draw(number, top: extra.minY, height: extra.height) }
        }
    }
}
