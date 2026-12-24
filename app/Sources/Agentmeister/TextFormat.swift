import Foundation

/// Форматтеры окна правки ввода (⌘E): JSON красиво и в одну строку, XML красиво, блок кода. Диапазоны в UTF-16,
/// как у NSTextView. Без выделения блок ищется вокруг курсора: JSON от ближайшей скобки выше до парной, XML от
/// ближайшего тега выше до строки, на которой кусок становится целым XML.
enum TextFormat {
    enum Kind { case json, xml }

    // MARK: JSON

    /// JSON заново с отступами в два пробела или в одну строку. Ключи и числа остаются как в исходнике:
    /// JSONSerialization только проверяет, что это JSON, сам текст перестраивается по токенам.
    static func json(_ text: String, pretty: Bool) -> String? {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = source.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])) != nil else { return nil }
        let chars = Array(source)
        var out = ""
        var depth = 0
        var inString = false, escape = false
        func newline() { out += "\n" + String(repeating: "  ", count: depth) }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            defer { i += 1 }
            if inString {
                out.append(c)
                if escape { escape = false } else if c == "\\" { escape = true } else if c == "\"" { inString = false }
                continue
            }
            switch c {
            case "\"":
                inString = true
                out.append(c)
            case "{", "[":
                // пустые {} и [] остаются в одну строку
                var j = i + 1
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                if j < chars.count, chars[j] == (c == "{" ? "}" : "]") {
                    out += String(c) + String(chars[j])
                    i = j
                    continue
                }
                out.append(c)
                depth += 1
                if pretty { newline() }
            case "}", "]":
                depth -= 1
                if pretty { newline() }
                out.append(c)
            case ",":
                out.append(c)
                if pretty { newline() }
            case ":":
                out += pretty ? ": " : ":"
            default:
                if !c.isWhitespace { out.append(c) }
            }
        }
        return out
    }

    // MARK: XML

    /// XML с отступами. Кусок с несколькими элементами подряд (два <activity> из манифеста) тоже: он форматируется
    /// внутри временного корня. Префиксы вроде android: без объявления пространства имен не мешают.
    /// Отступы и пустые элементы как написаны: <action/>, а не <action></action>.
    private static let printing: XMLNode.Options = [.nodePrettyPrint, .nodeCompactEmptyElement]

    static func xml(_ text: String) -> String? {
        let source = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard source.hasPrefix("<") else { return nil }
        if let doc = try? XMLDocument(xmlString: source, options: [.nodePreserveCDATA]) {
            if source.hasPrefix("<?xml") { return doc.xmlString(options: printing) }
            if let root = doc.rootElement() { return root.xmlString(options: printing) }
        }
        // кусок манифеста или layout: android: и tools: объявлены у корня файла, которого в куске нет
        let prefixes = Set(source.matches(of: #/(?:<\/?|\s)([A-Za-z_][\w.-]*):[A-Za-z_]/#).map { String($0.output.1) })
            .subtracting(["xml", "xmlns"]).sorted()
        let declared = prefixes.map { " xmlns:\($0)=\"urn:agentmeister:\($0)\"" }.joined()
        let wrapped = "<agentmeister-root\(declared)>" + source + "</agentmeister-root>"
        guard let doc = try? XMLDocument(xmlString: wrapped, options: [.nodePreserveCDATA]),
              let children = doc.rootElement()?.children, !children.isEmpty else { return nil }
        let parts = children.compactMap { node -> String? in
            let part = node.xmlString(options: printing)
                .replacing(#/ xmlns:[\w.-]+="urn:agentmeister:[\w.-]+"/#, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            // внутри временного корня вложенные строки получили его отступ
            let lines = part.components(separatedBy: "\n")
            let body = lines.dropFirst().map { $0.hasPrefix("    ") ? String($0.dropFirst(4)) : $0 }
            return part.isEmpty ? nil : ([lines[0]] + body).joined(separator: "\n")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    // MARK: Где форматировать

    /// Выделение, если оно есть, иначе блок вида kind вокруг курсора. nil, если такого блока нет.
    static func target(_ text: String, selection: NSRange, kind: Kind) -> NSRange? {
        if selection.length > 0 { return selection }
        return block(text, around: selection.location, kind: kind)
    }

    /// Блок JSON или XML, который начинается на строке курсора или выше и доходит до курсора.
    static func block(_ text: String, around caret: Int, kind: Kind) -> NSRange? {
        var finder = BlockFinder(text)
        return finder.block(around: caret, kind: kind)
    }

    // MARK: Блок кода

    /// Текст в блоке ``` с языком, если это JSON или XML.
    static func fenced(_ text: String) -> String {
        let body = text.trimmingCharacters(in: .newlines)
        let lang = json(body, pretty: false) != nil ? "json" : xml(body) != nil ? "xml" : ""
        return "```" + lang + "\n" + body + "\n```"
    }

    /// Что обернуть без выделения: блок JSON или XML у курсора, иначе абзац вокруг него.
    static func fenceTarget(_ text: String, selection: NSRange) -> NSRange? {
        if selection.length > 0 { return selection }
        if let block = block(text, around: selection.location, kind: .json) ?? block(text, around: selection.location, kind: .xml) {
            return block
        }
        let ns = text as NSString
        guard ns.length > 0 else { return nil }
        var first = ns.lineRange(for: NSRange(location: min(selection.location, ns.length - 1), length: 0))
        guard !ns.substring(with: first).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        var last = first
        while first.location > 0 {
            let above = ns.lineRange(for: NSRange(location: first.location - 1, length: 0))
            if ns.substring(with: above).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
            first = above
        }
        while NSMaxRange(last) < ns.length {
            let below = ns.lineRange(for: NSRange(location: NSMaxRange(last), length: 0))
            if ns.substring(with: below).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
            last = below
        }
        var end = NSMaxRange(last)
        if end > first.location, ns.character(at: end - 1) == 0x0A { end -= 1 }
        return NSRange(location: first.location, length: end - first.location)
    }
}

/// Ищет блоки JSON и XML в одном тексте. XMLDocument и JSONSerialization зовутся, только когда скобки или теги сошлись:
/// раньше целым XML пробовали назвать каждую строку до 500-й, и страница HTML, где <meta> и <br> не закрыты, разбиралась
/// десятки секунд. На весь текст отпущено steps знаков: дальше блоков не ищем, вставка могла быть любой.
struct BlockFinder {
    private let ns: NSString
    private let units: [UInt16]
    private(set) var steps: Int

    init(_ text: String, steps: Int = 3_000_000) {
        ns = text as NSString
        units = Array(text.utf16)
        self.steps = steps
    }

    /// Блок, который начинается на строке курсора или выше и доходит до курсора.
    mutating func block(around caret: Int, kind: TextFormat.Kind) -> NSRange? {
        guard ns.length > 0 else { return nil }
        let caret = min(max(caret, 0), ns.length)
        let openers = CharacterSet(charactersIn: kind == .json ? "{[" : "<")
        var line = ns.lineRange(for: NSRange(location: min(caret, ns.length - 1), length: 0))
        for _ in 0..<2000 where steps > 0 {
            let opener = ns.rangeOfCharacter(from: openers, range: line)
            if opener.location != NSNotFound, opener.location <= caret, let end = end(from: opener.location, kind: kind), end >= caret {
                return NSRange(location: opener.location, length: end - opener.location)
            }
            guard line.location > 0 else { break }
            line = ns.lineRange(for: NSRange(location: line.location - 1, length: 0))
        }
        return nil
    }

    /// Где кончается блок, который начинается ровно в start. Nil, если это не JSON или XML.
    mutating func end(from start: Int, kind: TextFormat.Kind) -> Int? {
        kind == .json ? jsonEnd(from: start) : xmlEnd(from: start)
    }

    private func text(_ start: Int, _ end: Int) -> String { ns.substring(with: NSRange(location: start, length: end - start)) }

    /// Разбор стоит дороже просмотра, и в счет идет дороже.
    private mutating func spend(_ start: Int, _ end: Int, parsed: Bool = false) { steps -= (end - start) * (parsed ? 8 : 1) }

    /// До парной скобки, и между ними должен быть JSON.
    private mutating func jsonEnd(from start: Int) -> Int? {
        var i = start, depth = 0
        var inString = false, escape = false
        defer { spend(start, i) }
        let stop = min(units.count, start + max(steps, 0))
        while i < stop {
            let u = units[i]
            i += 1
            if inString {
                if escape { escape = false } else if u == 0x5C { escape = true } else if u == 0x22 { inString = false }
                continue
            }
            switch u {
            case 0x22: inString = true
            case 0x7B, 0x5B: depth += 1
            case 0x7D, 0x5D:
                depth -= 1
                guard depth == 0 else { continue }
                spend(start, i, parsed: true)
                return TextFormat.json(text(start, i), pretty: false) == nil ? nil : i
            default: break
            }
        }
        return nil
    }

    /// Первая строка, на конце которой все открытые теги закрыты и кусок становится целым XML. Закрылся не тот тег или у
    /// атрибута нет кавычек: дальше целым XML он уже не станет.
    private mutating func xmlEnd(from start: Int) -> Int? {
        var i = start
        var open: [ArraySlice<UInt16>] = []
        // закрылся ли хоть один элемент: до него кусок может быть одним заголовком <?xml …?>
        var complete = false
        // конец последней разметки или последний знак >
        var last = -1
        defer { spend(start, i) }
        let stop = min(units.count, start + max(steps, 0))

        func skip(to end: [UInt16], from: Int) -> Int? {
            var j = from
            while j + end.count <= stop {
                if units[j] == end[0], units[j..<j + end.count].elementsEqual(end) { return j + end.count }
                j += 1
            }
            // конца нет до самого низа: этот просмотр тоже идет в счет, иначе <!-- на каждой строке искали бы без предела
            i = stop
            return nil
        }
        func starts(_ text: StaticString, at j: Int) -> Bool {
            j + text.utf8CodeUnitCount <= stop && text.withUTF8Buffer { bytes in
                bytes.indices.allSatisfy { units[j + $0] == UInt16(bytes[$0]) }
            }
        }
        func space(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 || u == 0x0A || u == 0x0D }

        while i <= stop {
            // конец строки или текста: все закрыто, и строка кончается знаком >
            if i == stop || units[i] == 0x0A {
                if i == stop, stop < units.count { return nil }
                if open.isEmpty, last > 0 {
                    spend(start, last, parsed: true)
                    if TextFormat.xml(text(start, last)) != nil { return last }
                    if complete || steps <= 0 { return nil }
                    last = -1
                }
                i += 1
                continue
            }
            let u = units[i]
            if u != 0x3C {
                if u == 0x3E { last = i + 1 } else if !space(u) { last = -1 }
                i += 1
                continue
            }
            if starts("<!--", at: i) {
                guard let end = skip(to: [0x2D, 0x2D, 0x3E], from: i + 4) else { return nil }
                i = end
            } else if starts("<![CDATA[", at: i) {
                guard let end = skip(to: [0x5D, 0x5D, 0x3E], from: i + 9) else { return nil }
                i = end
            } else if starts("<?", at: i) {
                guard let end = skip(to: [0x3F, 0x3E], from: i + 2) else { return nil }
                i = end
            } else if starts("<!", at: i) {
                // <!DOCTYPE …>, внутри бывают свои объявления в [ ]
                var depth = 0
                i += 2
                while i < stop, depth > 0 || units[i] != 0x3E {
                    if units[i] == 0x5B { depth += 1 } else if units[i] == 0x5D { depth -= 1 }
                    i += 1
                }
                guard i < stop else { return nil }
                i += 1
            } else {
                let closing = starts("</", at: i)
                i += closing ? 2 : 1
                let from = i
                while i < stop, !space(units[i]), units[i] != 0x2F, units[i] != 0x3E, units[i] != 0x3C { i += 1 }
                let name = units[from..<i]
                guard !name.isEmpty, i < stop else { return nil }
                if closing {
                    while i < stop, space(units[i]) { i += 1 }
                    guard i < stop, units[i] == 0x3E, let top = open.popLast(), top == name else { return nil }
                    complete = complete || open.isEmpty
                } else {
                    var empty = false
                    while i < stop, units[i] != 0x3E {
                        let c = units[i]
                        guard c != 0x3C else { return nil }
                        empty = c == 0x2F
                        i += 1
                        guard c == 0x3D else { continue }
                        while i < stop, space(units[i]) { i += 1 }
                        guard i < stop, units[i] == 0x22 || units[i] == 0x27 else { return nil }
                        guard let end = skip(to: [units[i]], from: i + 1) else { return nil }
                        i = end
                    }
                    guard i < stop else { return nil }
                    if !empty { open.append(name) } else { complete = complete || open.isEmpty }
                }
                i += 1
            }
            last = i
        }
        return nil
    }
}
