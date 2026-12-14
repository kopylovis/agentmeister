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

    /// Конец JSON-блока, который начинается скобкой в `start`: позиция после парной скобки.
    private static func jsonEnd(_ text: NSString, from start: Int) -> Int? {
        var depth = 0
        var inString = false, escape = false
        var i = start
        while i < text.length {
            let u = text.character(at: i)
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
                if depth == 0 { return i }
            default: break
            }
        }
        return nil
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
        let ns = text as NSString
        guard ns.length > 0 else { return nil }
        let caret = min(max(caret, 0), ns.length)
        var line = ns.lineRange(for: NSRange(location: min(caret, ns.length - 1), length: 0))
        for _ in 0..<2000 {
            let opener = ns.rangeOfCharacter(from: CharacterSet(charactersIn: kind == .json ? "{[" : "<"), range: line)
            if opener.location != NSNotFound, opener.location <= caret, let end = end(ns, from: opener.location, kind: kind),
               end >= caret {
                return NSRange(location: opener.location, length: end - opener.location)
            }
            guard line.location > 0 else { break }
            line = ns.lineRange(for: NSRange(location: line.location - 1, length: 0))
        }
        return nil
    }

    private static func end(_ ns: NSString, from start: Int, kind: Kind) -> Int? {
        switch kind {
        case .json:
            guard let end = jsonEnd(ns, from: start),
                  json(ns.substring(with: NSRange(location: start, length: end - start)), pretty: false) != nil else { return nil }
            return end
        case .xml:
            // первая строка, на конце которой кусок становится целым XML
            var line = ns.lineRange(for: NSRange(location: start, length: 0))
            for _ in 0..<500 {
                var end = NSMaxRange(line)
                while end > start, let scalar = UnicodeScalar(ns.character(at: end - 1)),
                      CharacterSet.whitespacesAndNewlines.contains(scalar) { end -= 1 }
                if end > start, ns.character(at: end - 1) == 0x3E,
                   xml(ns.substring(with: NSRange(location: start, length: end - start))) != nil { return end }
                guard NSMaxRange(line) < ns.length else { break }
                line = ns.lineRange(for: NSRange(location: NSMaxRange(line), length: 0))
            }
            return nil
        }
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
