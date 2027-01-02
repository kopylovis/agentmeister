import Foundation

/// Поиск подстроки в байтах строки переписки, до разбора JSON и без String: строки бывают по мегабайту (картинки,
/// вывод команд), а нужны из них единицы.
enum TranscriptBytes {
    static func contains(_ line: Data, _ needle: StaticString) -> Bool {
        line.withUnsafeBytes { hay in
            guard let base = hay.baseAddress, hay.count >= needle.utf8CodeUnitCount else { return false }
            return memmem(base, hay.count, needle.utf8Start, needle.utf8CodeUnitCount) != nil
        }
    }
}

/// Чтение переписки строками, кусками по 4 МБ. Большие переписки доходят до сотен мегабайт, и целиком в память они
/// не читаются.
enum TranscriptLines {
    static let chunk = 4 << 20
    private static let newline = UInt8(ascii: "\n")

    static func size(_ path: String) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.uint64Value
    }

    /// Отдать целые строки, начиная с места offset, которое стоит на начале строки. Возвращает место, до которого
    /// дочитали: недописанная последняя строка дочитается в следующий раз.
    /// enough: дальше не читать.
    static func read(_ path: String, from offset: UInt64, chunk: Int = chunk, enough: () -> Bool = { false }, _ line: (Data) -> Void) -> UInt64 {
        guard let handle = FileHandle(forReadingAtPath: path) else { return offset }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil else { return offset }
        var done = offset, rest = Data()
        while !enough(), autoreleasepool(invoking: {
            guard let part = try? handle.read(upToCount: chunk), !part.isEmpty else { return false }
            guard let last = part.lastIndex(of: newline) else {
                rest.append(part)
                return true
            }
            let lines = rest + part[part.startIndex...last]
            rest = Data(part[(last + 1)...])
            done += UInt64(lines.count)
            for text in lines.split(separator: newline) { line(Data(text)) }
            return true
        }) {}
        return done
    }

    /// Начало строки, раньше которой все записи старше date. Записи идут по времени, поэтому место ищется делением
    /// пополам, а не чтением всего файла. Не нашлось времени, значит с начала.
    static func offset(_ path: String, since date: Date) -> UInt64 {
        guard let size = size(path), size > UInt64(chunk), let handle = FileHandle(forReadingAtPath: path) else { return 0 }
        defer { try? handle.close() }
        var low: UInt64 = 0, high = size
        while high - low > 1 << 20 {
            let middle = low + (high - low) / 2
            if let (start, time) = stamp(handle, from: middle, to: high), time < date {
                // строка на start старше date: искать дальше нее
                if start <= low { break }
                low = start
            } else {
                high = middle
            }
        }
        return low
    }

    private static let stampRe = try! NSRegularExpression(pattern: #""timestamp":"(\d{4}-\d\d-\d\dT[0-9:.]+Z)""#)

    /// Первая строка после from, у которой есть время: ее начало и время.
    private static func stamp(_ handle: FileHandle, from: UInt64, to end: UInt64) -> (UInt64, Date)? {
        var start = from
        while start < end {
            guard (try? handle.seek(toOffset: start)) != nil, let part = try? handle.read(upToCount: 256 << 10), !part.isEmpty else { return nil }
            guard let first = part.firstIndex(of: newline) else {
                start += UInt64(part.count)
                continue
            }
            let text = String(decoding: part[(first + 1)...], as: UTF8.self)
            if let match = stampRe.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let range = Range(match.range(at: 1), in: text) {
                let f = ISO8601DateFormatter()
                f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                if let time = f.date(from: String(text[range])) ?? ISO8601DateFormatter().date(from: String(text[range])) {
                    return (start + UInt64(first + 1), time)
                }
            }
            start += UInt64(max(first + 1, part.count - 64))
        }
        return nil
    }
}

/// Сколько токенов в контексте сессии Claude Code, по ее переписке в ~/.claude/projects. Та же логика, что у
/// claude_slim.context_tokens: последний ответ модели (вход вместе с кэшем) или граница /compact.
enum SessionContext {
    /// Порог, после которого /slim советует /compact: compact_hint_k из agentmeister defaults, его присылает app-state.
    nonisolated(unsafe) static var compactHint = 200_000

    /// Файл переписки по id сессии. Папка проекта зависит от cwd сессии, поэтому ищем по всем и запоминаем.
    nonisolated(unsafe) private static var paths: [String: String] = [:]
    /// Когда файл не нашелся. У новой сессии переписки еще нет, а спрашивают ее каждые 150 мс: папки проектов
    /// заново обходим не чаще раза в 2 секунды.
    nonisolated(unsafe) private static var misses: [String: Date] = [:]
    private static let lock = NSLock()

    static func file(_ sessionId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        if let known = paths[sessionId], fm.fileExists(atPath: known) { return known }
        if let missed = misses[sessionId], Date().timeIntervalSince(missed) < 2 { return nil }
        let root = (LoginEnvironment.claudeHome as NSString).appendingPathComponent("projects")
        for dir in (try? fm.contentsOfDirectory(atPath: root)) ?? [] {
            let path = "\(root)/\(dir)/\(sessionId).jsonl"
            if fm.fileExists(atPath: path) {
                paths[sessionId] = path
                misses[sessionId] = nil
                return path
            }
        }
        misses[sessionId] = Date()
        return nil
    }

    /// Ответил ли агент в сессии хоть раз. Без ответа продолжать нечего: --resume такую сессию не найдет, а переписка
    /// только из служебных команд удаляется сама. Правило то же, что у списка сессий в app_state.py.
    static func answered(_ sessionId: String, codex: Bool) -> Bool {
        (codex ? codexFile(sessionId) : file(sessionId)).map { answered(path: $0, codex: codex) } ?? false
    }

    /// Читаем до первого ответа, он лежит в начале. Окно в это время ждет, поэтому дальше parts кусков (64 МБ) не ищем.
    static func answered(path: String, codex: Bool, parts: Int = 256) -> Bool {
        var found = false, read = 0
        let enough = {
            read += 1
            return found || read > parts
        }
        _ = TranscriptLines.read(path, from: 0, chunk: 256 << 10, enough: enough) { raw in
            guard !found, TranscriptBytes.contains(raw, "\"assistant\"") || codex && TranscriptBytes.contains(raw, "\"AgentMessage\""),
                  let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { return }
            guard codex else {
                found = o["type"] as? String == "assistant"
                return
            }
            guard let payload = o["payload"] as? [String: Any] else { return }
            let item = payload["item"] as? [String: Any]
            found = o["type"] as? String == "response_item" && payload["type"] as? String == "message" && payload["role"] as? String == "assistant"
                || o["type"] as? String == "event_msg" && payload["type"] as? String == "item_completed" && item?["type"] as? String == "AgentMessage"
        }
        return found
    }

    /// Последняя подходящая строка с конца файла. Сначала читаются последние 256 КБ, и только если там ничего
    /// нет, хвост в limit байт: нужная строка почти всегда в самом конце, а опрос идет каждые 10 секунд.
    static func lastMatch<T>(in path: String, limit: UInt64, _ match: (Data) -> T?) -> T? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        var tail: UInt64 = 256 << 10
        while true {
            let take = min(tail, limit)
            try? handle.seek(toOffset: size > take ? size - take : 0)
            guard let data = try? handle.readToEnd() else { return nil }
            var lines = data.split(separator: UInt8(ascii: "\n"))[...]
            // первая строка неполного хвоста обрезана
            if size > take, !lines.isEmpty { lines = lines.dropFirst() }
            for line in lines.reversed() {
                if let found = match(Data(line)) { return found }
            }
            if take >= limit || take >= size { return nil }
            tail = limit
        }
    }

    /// Последний ответ агента текстом: у Claude Code последнее сообщение assistant с текстом в переписке, у Codex
    /// последнее agent_message в rollout. Для push «закончил» и «ждет»: по нему видно, чем кончился ход.
    static func lastReply(agent: String, sessionId: String) -> String? {
        let path = agent == "codex" ? codexFile(sessionId) : file(sessionId)
        guard let path else { return nil }
        return lastMatch(in: path, limit: 4 << 20) { raw in
            agent == "codex" ? codexReply(raw) : claudeReply(raw)
        }
    }

    static func claudeReply(_ raw: Data) -> String? {
        guard TranscriptBytes.contains(raw, "\"assistant\""),
              let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], o["type"] as? String == "assistant",
              let content = (o["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return nil }
        let text = content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Старый Codex пишет agent_message, новый item_completed с AgentMessage, и его вопрос человеку тоже такая запись.
    static func codexReply(_ raw: Data) -> String? {
        guard TranscriptBytes.contains(raw, "\"agent_message\"") || TranscriptBytes.contains(raw, "\"AgentMessage\""),
              let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], o["type"] as? String == "event_msg",
              let payload = o["payload"] as? [String: Any] else { return nil }
        let found: String?
        switch payload["type"] as? String {
        case "agent_message": found = payload["message"] as? String
        case "item_completed":
            guard let item = payload["item"] as? [String: Any], item["type"] as? String == "AgentMessage" else { return nil }
            found = (item["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined(separator: "\n")
        default: found = nil
        }
        guard let text = found?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// Токены в контексте и размер окна, если он известен.
    struct Usage: Equatable {
        let used: Int
        let size: Int?

        /// Сколько процентов окна модели занято. Nil, если окно неизвестно.
        var percent: Int? { size.map { min(100, used * 100 / max(1, $0)) } }

        /// Порог "пора сжать": 200 тыс. или 80% окна, если окно меньше.
        var over: Bool { used >= min(SessionContext.compactHint, size.map { $0 * 4 / 5 } ?? .max) }
    }

    /// Контекст сессии Claude Code: токены из переписки, окно из файла promptsill. Окно в переписку не попадает,
    /// его знает только строка состояния, и promptsill пишет его в ~/.cache/promptsill/context/<сессия>.json.
    static func claude(_ sessionId: String) -> Usage? {
        guard let used = tokens(sessionId) else { return nil }
        let size = statusLine(sessionId)?["size"] as? Int
        return Usage(used: used, size: size.flatMap { $0 > 0 ? $0 : nil })
    }

    /// Модель сессии из того же файла promptsill.
    static func model(_ sessionId: String) -> String? { statusLine(sessionId)?["model"] as? String }

    private static func statusLine(_ sessionId: String) -> [String: Any]? {
        let cache = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? (NSHomeDirectory() as NSString).appendingPathComponent(".cache")
        let file = (cache as NSString).appendingPathComponent("promptsill/context/\(sessionId).json")
        return FileManager.default.contents(atPath: file).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    /// Контекст треда Codex из его rollout: последнее событие token_count, в нем и токены, и окно модели.
    static func codex(_ threadId: String) -> Usage? {
        guard let path = codexFile(threadId) else { return nil }
        return lastMatch(in: path, limit: 4 << 20) { raw in
            guard TranscriptBytes.contains(raw, "\"token_count\""),
                  let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let payload = o["payload"] as? [String: Any], payload["type"] as? String == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let used = (info["last_token_usage"] as? [String: Any])?["total_tokens"] as? Int else { return nil }
            let window = info["model_context_window"] as? Int
            return Usage(used: used, size: window.flatMap { $0 > 0 ? $0 : nil })
        }
    }

    nonisolated(unsafe) private static var codexPaths: [String: String] = [:]

    /// rollout треда: ~/.codex/sessions/ГГГГ/ММ/ДД/rollout-<время>-<id>.jsonl, свежие дни первыми.
    static func codexFile(_ threadId: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        if let known = codexPaths[threadId], fm.fileExists(atPath: known) { return known }
        let root = (LoginEnvironment.codexHome as NSString).appendingPathComponent("sessions")
        let suffix = "-\(threadId.lowercased()).jsonl"
        for year in ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted(by: >) {
            for month in ((try? fm.contentsOfDirectory(atPath: "\(root)/\(year)")) ?? []).sorted(by: >) {
                for day in ((try? fm.contentsOfDirectory(atPath: "\(root)/\(year)/\(month)")) ?? []).sorted(by: >) {
                    let dir = "\(root)/\(year)/\(month)/\(day)"
                    if let name = (try? fm.contentsOfDirectory(atPath: dir))?.first(where: { $0.lowercased().hasSuffix(suffix) }) {
                        codexPaths[threadId] = "\(dir)/\(name)"
                        return codexPaths[threadId]
                    }
                }
            }
        }
        return nil
    }

    /// 84k, 279k, 1M, 1.2M, как в строке promptsill.
    static func short(_ n: Int) -> String {
        if n < 1_000_000 { return "\(max(1, Int((Double(n) / 1000).rounded())))k" }
        let m = (Double(n) / 1_000_000 * 10).rounded() / 10
        return (m == m.rounded() ? String(Int(m)) : String(m)) + "M"
    }

    static func tokens(_ sessionId: String) -> Int? {
        guard let path = file(sessionId) else { return nil }
        // граница /compact без postTokens тоже конец поиска, поэтому найденное значение само бывает nil
        let found: Int?? = lastMatch(in: path, limit: 8 << 20) { raw -> Int?? in
            guard TranscriptBytes.contains(raw, "\"usage\"") || TranscriptBytes.contains(raw, "\"compact_boundary\""),
                  let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  o["isSidechain"] as? Bool != true else { return nil }
            if o["type"] as? String == "system", o["subtype"] as? String == "compact_boundary" {
                return .some((o["compactMetadata"] as? [String: Any])?["postTokens"] as? Int)
            }
            if o["type"] as? String == "assistant",
               let usage = (o["message"] as? [String: Any])?["usage"] as? [String: Any] {
                let total = ["input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"]
                    .reduce(0) { $0 + ((usage[$1] as? Int) ?? 0) }
                if total > 0 { return .some(total) }
            }
            return nil
        }
        return found ?? nil
    }
}
