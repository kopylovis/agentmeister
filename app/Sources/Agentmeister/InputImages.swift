import AppKit

/// Картинки в окне правки ввода (⌘E): [Image #N], файл которой приложение знает, показывается миниатюрой в тексте.
/// Миниатюра это вложение, которое помнит свой номер: агенту, переводу, формату и буферу обмена уходит снова
/// текст [Image #N]. Delete убирает картинку из сообщения, ⌘Z возвращает.
enum InputImages {
    /// Вложение с номером картинки агента.
    final class Attachment: NSTextAttachment {
        let number: Int
        let url: URL

        init(number: Int, url: URL, image: NSImage) {
            self.number = number
            self.url = url
            super.init(data: nil, ofType: nil)
            self.image = image
            bounds = CGRect(x: 0, y: -5, width: image.size.width, height: image.size.height)
        }

        required init?(coder: NSCoder) { nil }
    }

    static let token = try! NSRegularExpression(pattern: #"\[Image #(\d+)\]"#)

    /// Высота миниатюры: около трех строк текста.
    static let height: CGFloat = 56

    /// Текст с миниатюрами вместо [Image #N], для которых `file` знает файл. Остальные остаются текстом.
    static func attributed(_ text: String, attributes: [NSAttributedString.Key: Any],
                           file: (Int) -> URL?) -> NSAttributedString {
        let out = NSMutableAttributedString(string: text, attributes: attributes)
        let matches = token.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
        for match in matches.reversed() {
            guard let number = Int((text as NSString).substring(with: match.range(at: 1))), let url = file(number),
                  let image = thumbnail(url, number: number) else { continue }
            let piece = NSMutableAttributedString(attachment: Attachment(number: number, url: url, image: image))
            piece.addAttributes(attributes, range: NSRange(location: 0, length: piece.length))
            out.replaceCharacters(in: match.range, with: piece)
        }
        return out
    }

    /// Текст куска поля, где миниатюры снова [Image #N].
    static func plain(_ text: NSAttributedString, range: NSRange? = nil) -> String {
        let range = range ?? NSRange(location: 0, length: text.length)
        var out = ""
        text.enumerateAttribute(.attachment, in: range) { value, piece, _ in
            if let attachment = value as? Attachment {
                out += String(repeating: "[Image #\(attachment.number)]", count: piece.length)
            } else {
                out += text.attributedSubstring(from: piece).string.replacingOccurrences(of: "\u{FFFC}", with: "")
            }
        }
        return out
    }

    /// Миниатюра высотой `height` со скругленными углами, тонкой рамкой и номером в углу.
    static func thumbnail(_ url: URL, number: Int) -> NSImage? {
        guard let source = NSImage(contentsOf: url), source.size.width > 0, source.size.height > 0 else { return nil }
        let width = min(max(height * source.size.width / source.size.height, 24), height * 3)
        let size = NSSize(width: width, height: height)
        return NSImage(size: size, flipped: false) { rect in
            let shape = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            // номер на подложке в левом нижнем углу
            let label = NSAttributedString(string: "#\(number)", attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white,
            ])
            let pad = NSRect(x: 4, y: 4, width: label.size().width + 8, height: label.size().height + 2)
            NSColor.black.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: pad, xRadius: 4, yRadius: 4).fill()
            label.draw(at: NSPoint(x: pad.minX + 4, y: pad.minY + 1))
            NSGraphicsContext.restoreGraphicsState()
            NSColor.separatorColor.setStroke()
            shape.lineWidth = 1
            shape.stroke()
            return true
        }
    }
}
