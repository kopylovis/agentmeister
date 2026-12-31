import Foundation
import SwiftTerm

/// Ссылки на экране чужой вкладки: именованные (OSC 8) приходят с отрезками строки, остальные видны в самом тексте.
enum RemoteLinks {
    /// Длиннее этого адрес не передается: места в сообщении на весь экран 48 КБ.
    static let maxLength = 2048

    /// Адрес, который можно открыть в браузере. Агент пишет в терминал что угодно, поэтому только http и https.
    static func web(_ s: String?) -> String? {
        guard let s, s.utf8.count <= maxLength, let url = URL(string: s), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, !s.unicodeScalars.contains(where: { $0.value <= 0x20 || (0x7f...0x9f).contains($0.value) }) else { return nil }
        return s
    }

    /// Адрес из ячейки SwiftTerm: "параметры;адрес".
    static func target(_ payload: String) -> String? {
        web(payload.firstIndex(of: ";").map { String(payload[payload.index(after: $0)...]) })
    }

    private static let pattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"'`]+"#)

    /// Адреса в тексте без хвостовой пунктуации и непарной закрывающей скобки, как на телефоне (TextLinks).
    static func find(_ text: String) -> [NSRange] {
        guard text.contains("://") else { return [] }
        let ns = text as NSString
        return pattern.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
            var url = ns.substring(with: m.range)
            while let last = url.last, ".,;:!?\u{2026}".contains(last) { url.removeLast() }
            while let last = url.last, let open = [")": "(", "]": "[", "}": "{"][String(last)],
                  url.filter({ $0 == last }).count > url.filter({ String($0) == open }).count { url.removeLast() }
            return NSRange(location: m.range.location, length: (url as NSString).length)
        }
    }

    /// Все ссылки строки: место и адрес. Там, где есть именованная, адрес из текста не берется: он бывает обрезан переносом.
    static func all(_ text: String, _ runs: [RemoteScreen.Run]) -> [(range: NSRange, url: URL)] {
        let length = (text as NSString).length
        let named = runs.compactMap { r -> (range: NSRange, url: URL)? in
            guard r.start < length, let url = r.link.flatMap({ URL(string: $0) }) else { return nil }
            return (NSRange(location: r.start, length: min(r.length, length - r.start)), url)
        }
        let plain = find(text).compactMap { range -> (range: NSRange, url: URL)? in
            guard !named.contains(where: { NSIntersectionRange($0.range, range).length > 0 }),
                  let url = web((text as NSString).substring(with: range)).flatMap({ URL(string: $0) }) else { return nil }
            return (range, url)
        }
        return named + plain
    }
}

/// Terminal вкладки. SwiftTerm сам его не отдает, а в снимках экрана адресов ссылок нет, поэтому берем его из
/// обработчиков вида. Они приходят с потока разбора, под замком терминала: здесь только запоминаем.
final class TerminalCore: @unchecked Sendable {
    private let lock = NSLock()
    private weak var terminal: Terminal?
    private var cursorShown = true

    func keep(_ t: Terminal, cursor: Bool) { lock.withLock { terminal = t; cursorShown = cursor } }

    /// Курсор рисует терминал. Claude Code прячет его и рисует свой.
    var cursorVisible: Bool { lock.withLock { cursorShown } }

    /// Строка буфера у верхнего края вида, в тех же номерах, что у scrollTo(row:).
    var topRow: Int? {
        guard let t = lock.withLock({ terminal }) else { return nil }
        return t.terminalLock.withLock { t.getTopVisibleRow() }
    }

    /// Адреса OSC 8 в строках терминала: номер строки → колонка → адрес.
    func links(_ rows: Range<Int>) -> [Int: [Int: String]] {
        guard let t = lock.withLock({ terminal }) else { return [:] }
        return t.terminalLock.withLock {
            var out: [Int: [Int: String]] = [:]
            // у всех ячеек ссылки адрес один и тот же, разбираем его один раз
            var known: [String: String?] = [:]
            for row in rows {
                guard let line = t.getScrollInvariantLine(row: row) else { continue }
                for col in 0..<t.cols {
                    let cell = line[col]
                    guard cell.hasPayload, let payload = cell.getPayload() as? String else { continue }
                    let url = known[payload] ?? RemoteLinks.target(payload)
                    known[payload] = .some(url)
                    if let url { out[row, default: [:]][col] = url }
                }
            }
            return out
        }
    }
}
