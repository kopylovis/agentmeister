import AppKit

/// Подсветка текста в окне правки ввода (⌘E): ключи и строки JSON, его значения, теги XML, ссылки агента
/// (@файл, [Image #N], [Pasted text #N], /команда в начале строки), черты ``` и `код`. Только цвет текста, без
/// разбора языка: регулярные выражения по всему тексту после каждой правки. Цвета из палитры Ink.
enum InputHighlight {
    enum Kind: Equatable { case key, string, literal, tag, reference, code, heading, emphasis, list, comment, keyword }

    /// Как красить текст: "Авто" узнает JSON, XML и ссылки агента сам, остальные режимы выбирают язык в окне.
    enum Mode: String, CaseIterable, Identifiable {
        case auto, plain, markdown, json, xml, yaml, sql
        var id: String { rawValue }

        func title(_ l: L) -> String {
            switch self {
            case .auto: return l.t("Авто", "Auto")
            case .plain: return l.t("Текст", "Plain text")
            case .markdown: return "Markdown"
            case .json: return "JSON"
            case .xml: return "XML"
            case .yaml: return "YAML"
            case .sql: return "SQL"
            }
        }
    }

    private static let tag = (#"</?[A-Za-z_][\w:.-]*(?:\s[^<>\n]*?)?/?>"#, Kind.tag)
    private static let key = (#""(?:[^"\\\n]|\\.)*"(?=\s*:)"#, Kind.key)
    private static let string = (#""(?:[^"\\\n]|\\.)*""#, Kind.string)
    // значения только там, где их ждет JSON: числа в прозе остаются как есть
    private static let literal = (#"(?<=[:\[,]\s{0,40})(?:true|false|null|-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)\b"#, Kind.literal)
    private static let reference = (#"(?<![\w@])@[\w./~-]+|\[(?:Image|Pasted text) #\d+[^\]\n]*\]|(?m:^/[\w:-]+)"#, Kind.reference)
    private static let code = (#"(?m:^\s*```.*$)|`[^`\n]+`"#, Kind.code)

    /// Правила режима по порядку: уже занятые символы следующие правила не трогают.
    private static let patterns: [Mode: [(String, Kind)]] = [
        .auto: [tag, key, string, literal, reference, code],
        .plain: [],
        .markdown: [
            code,
            (#"(?m:^ {0,3}#{1,6} .*$)"#, .heading),
            (#"(?m:^ {0,3}>.*$)"#, .comment),
            (#"(?m:^\s*(?:[-*+]|\d+[.)])(?= ))"#, .list),
            (#"\[[^\]\n]+\]\([^)\n]+\)"#, .key),
            (#"\*\*[^*\n]+\*\*|__[^_\n]+__|(?<![*\w])\*[^*\n]+\*(?![*\w])|(?<![_\w])_[^_\n]+_(?![_\w])"#, .emphasis),
            reference,
        ],
        .json: [key, string, literal],
        .xml: [(#"<!--[\s\S]*?-->"#, .comment), tag],
        .yaml: [
            (#"(?m:#.*$)"#, .comment),
            (#"(?m:^\s*(?:- )?[\w.-]+(?=:(?:\s|$)))"#, .key),
            (#""(?:[^"\\\n]|\\.)*"|'[^'\n]*'"#, .string),
            (#"(?<=:\s{1,40})(?:true|false|null|~|-?\d+(?:\.\d+)?)\s*$"#, .literal),
            (#"(?m:^\s*-(?= ))"#, .list),
        ],
        .sql: [
            (#"--.*$|/\*[\s\S]*?\*/"#, .comment),
            (#"'(?:[^'\n]|'')*'"#, .string),
            (#"(?i)\b(?:select|from|where|and|or|not|in|is|null|join|left|right|inner|outer|full|on|as|group|by|order|having|limit|offset|insert|into|values|update|set|delete|create|table|index|view|drop|alter|add|primary|key|foreign|references|distinct|union|all|case|when|then|else|end|with|returning|exists|between|like|asc|desc|default|constraint|unique|count|sum|avg|min|max)\b"#, .keyword),
            (#"\b-?\d+(?:\.\d+)?\b"#, .literal),
        ],
    ]
    private static let rules: [Mode: [(NSRegularExpression, Kind)]] = patterns.mapValues { list in
        list.map { (try! NSRegularExpression(pattern: $0.0, options: [.anchorsMatchLines]), $0.1) }
    }

    /// Куски текста и их вид. Правила идут по порядку, и уже занятые символы следующие правила не трогают: ключ не
    /// станет строкой, а число внутри строки значением.
    static func tokens(in text: String, mode: Mode = .auto) -> [(NSRange, Kind)] {
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        var taken = IndexSet()
        var out: [(NSRange, Kind)] = []
        for (regex, kind) in rules[mode] ?? [] {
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
        case .code, .comment: return dynamic(0x646873, 0x9095A1)  // Ink.faint
        case .heading: return dynamic(0x1F5FD1, 0x8DB8FF)    // Ink.link
        case .emphasis: return dynamic(0x0E7A6D, 0x8FE3D6)   // Ink.teal
        case .list: return dynamic(0x9A5800, 0xF0AE4A)       // Ink.amber
        case .keyword: return dynamic(0x7B5BD6, 0xB79CFF)    // Ink.subtask
        }
    }

    private static func dynamic(_ light: UInt32, _ dark: UInt32) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(hex: dark) : NSColor(hex: light)
        }
    }

    /// Перекрасить весь текст: сначала обычный цвет, потом куски.
    static func apply(to storage: NSTextStorage, mode: Mode = .auto) {
        let all = NSRange(location: 0, length: storage.length)
        storage.removeAttribute(.foregroundColor, range: all)
        storage.addAttribute(.foregroundColor, value: NSColor.textColor, range: all)
        guard storage.length <= limit else { return }
        for (range, kind) in tokens(in: storage.string, mode: mode) {
            storage.addAttribute(.foregroundColor, value: color(kind), range: range)
        }
    }

    /// Делегат хранилища текста поля: после каждой правки символов перекрашивает текст. Атрибуты здесь меняются
    /// без записи в историю отмены.
    final class Delegate: NSObject, NSTextStorageDelegate {
        var mode: Mode = .auto

        func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                         range editedRange: NSRange, changeInLength delta: Int) {
            guard editedMask.contains(.editedCharacters) else { return }
            InputHighlight.apply(to: textStorage, mode: mode)
        }
    }
}
