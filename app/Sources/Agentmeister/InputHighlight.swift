import AppKit

/// Подсветка текста в окне правки ввода (⌘E): ключи и строки JSON, его значения, теги XML, ссылки агента
/// (@файл, [Image #N], [Pasted text #N], /команда в начале строки), черты ``` и `код`. Только цвет текста, без
/// разбора языка: регулярные выражения по всему тексту после каждой правки. Цвета из палитры Ink.
enum InputHighlight {
    enum Kind: Equatable { case key, string, literal, tag, reference, code }

    private static let patterns: [(String, Kind)] = [
        // тег целиком, вместе со значениями атрибутов в кавычках
        (#"</?[A-Za-z_][\w:.-]*(?:\s[^<>\n]*?)?/?>"#, .tag),
        // строка, а с двоеточием после нее ключ
        (#""(?:[^"\\\n]|\\.)*"(?=\s*:)"#, .key),
        (#""(?:[^"\\\n]|\\.)*""#, .string),
        // значения только там, где их ждет JSON: числа в прозе остаются как есть
        (#"(?<=[:\[,]\s{0,40})(?:true|false|null|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#, .literal),
        (#"(?<![\w@])@[\w./~-]+|\[(?:Image|Pasted text) #\d+[^\]\n]*\]|(?m:^/[\w:-]+)"#, .reference),
        (#"(?m:^\s*```.*$)|`[^`\n]+`"#, .code),
    ]
    private static let rules: [(NSRegularExpression, Kind)] = patterns.map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// Куски текста и их вид. Правила идут по порядку, и уже занятые символы следующие правила не трогают: ключ не
    /// станет строкой, а число внутри строки значением.
    static func tokens(in text: String) -> [(NSRange, Kind)] {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        var taken = IndexSet()
        var out: [(NSRange, Kind)] = []
        for (regex, kind) in rules {
            for match in regex.matches(in: text, range: all) where match.range.length > 0 {
                let range = match.range
                guard !taken.intersects(integersIn: range.location..<NSMaxRange(range)) else { continue }
                taken.insert(integersIn: range.location..<NSMaxRange(range))
                out.append((range, kind))
            }
        }
        return out.sorted { $0.0.location < $1.0.location }
    }

    /// Больше этого не красим: на огромной вставке подсветка после каждой буквы стала бы заметна.
    static let limit = 300_000

    static func color(_ kind: Kind) -> NSColor {
        switch kind {
        case .key: return dynamic(0x1F5FD1, 0x8DB8FF)        // Ink.link
        case .string: return dynamic(0x0E7A6D, 0x8FE3D6)     // Ink.teal
        case .literal: return dynamic(0x9A5800, 0xF0AE4A)    // Ink.amber
        case .tag: return dynamic(0x7B5BD6, 0xB79CFF)        // Ink.subtask
        case .reference: return dynamic(0x7A4300, 0xF5C37A)  // Ink.claudeBadge
        case .code: return dynamic(0x646873, 0x9095A1)       // Ink.faint
        }
    }

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }

    /// Перекрасить весь текст: сначала обычный цвет, потом куски.
    static func apply(to storage: NSTextStorage) {
        let all = NSRange(location: 0, length: storage.length)
        storage.removeAttribute(.foregroundColor, range: all)
        storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: all)
        guard storage.length <= limit else { return }
        for (range, kind) in tokens(in: storage.string) {
            storage.addAttribute(.foregroundColor, value: color(kind), range: range)
        }
    }

    /// Делегат хранилища текста поля: после каждой правки символов перекрашивает текст. Атрибуты здесь меняются
    /// без записи в историю отмены.
    final class Delegate: NSObject, NSTextStorageDelegate {
        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            InputHighlight.apply(to: textStorage)
        }
    }
}
