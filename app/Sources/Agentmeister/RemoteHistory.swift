import Foundation

/// История запросов вкладки для стрелок ↑ и ↓ на телефоне (remote/PROTOCOL.md, `history`). Телефон листает ее в
/// своей строке ввода, а не клавишами в поле агента: поле ввода агента на телефон не идет.
/// Claude Code: ~/.claude/history.jsonl, запросы этого проекта (так же листает ↑ в самом Claude Code).
/// Codex: ~/.codex/history.jsonl, запросы этой сессии.
enum RemoteHistory {
    static let limit = 50
    static let itemLimit = 2000
    /// Сколько байт истории читать с конца файла.
    static let tail = 4 * 1024 * 1024

    /// Новые первыми, без повторов подряд. hidden: переписки скрытых вкладок. История у проекта общая, и без этого запрос
    /// из скрытой вкладки пришел бы через соседнюю.
    static func claude(_ lines: [Substring], project: String, hidden: Set<String>) -> [String] {
        var out: [String] = []
        for line in lines.reversed() {
            guard out.count < limit, let o = object(line), o["project"] as? String == project,
                  (o["sessionId"] as? String).map(hidden.contains) != true, var text = o["display"] as? String else { continue }
            text = expandPastes(text, o["pastedContents"] as? [String: Any] ?? [:])
            add(text, to: &out)
        }
        return out
    }

    static func codex(_ lines: [Substring], session: String) -> [String] {
        var out: [String] = []
        for line in lines.reversed() {
            guard out.count < limit, let o = object(line), (o["session_id"] as? String)?.lowercased() == session.lowercased(),
                  let text = o["text"] as? String else { continue }
            add(text, to: &out)
        }
        return out
    }

    /// "[Pasted text #1 +20 lines]" заменяется самим вставленным текстом, если он сохранен.
    static func expandPastes(_ text: String, _ pasted: [String: Any]) -> String {
        guard text.contains("[Pasted text #"), let re = try? NSRegularExpression(pattern: #"\[Pasted text #(\d+)[^\]]*\]"#) else { return text }
        var out = text
        for m in re.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let all = Range(m.range, in: text), let idr = Range(m.range(at: 1), in: text),
                  let item = pasted[String(text[idr])] as? [String: Any], item["type"] as? String == "text",
                  let content = item["content"] as? String else { continue }
            out.replaceSubrange(all, with: content)
        }
        return out
    }

    static func lines(_ path: String) -> [Substring] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? h.close() }
        let size = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: size > UInt64(tail) ? size - UInt64(tail) : 0)
        let data = (try? h.readToEnd()) ?? Data()
        var lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        if size > UInt64(tail), !lines.isEmpty { lines.removeFirst() }  // первая строка оборвана на середине
        return lines
    }

    private static func object(_ line: Substring) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }

    private static func add(_ text: String, to out: inout [String]) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, out.last != t else { return }
        out.append(t.count <= itemLimit ? t : String(t.prefix(itemLimit)))
    }

    /// Список, который влезает в одно сообщение канала: лишнее срезается с конца (самое старое).
    static func fit(_ items: [String], bytes: Int = 48_000) -> [String] {
        var total = 0
        var out: [String] = []
        for item in items {
            total += item.utf8.count + 8
            if total > bytes { break }
            out.append(item)
        }
        return out
    }
}
