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

    static func codexReply(_ raw: Data) -> String? {
        guard TranscriptBytes.contains(raw, "\"agent_message\""),
              let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let payload = o["payload"] as? [String: Any], payload["type"] as? String == "agent_message",
              let text = (payload["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    /// Токены в контексте и размер окна, если он известен.
    struct Usage: Equatable {
        let used: Int
        let size: Int?

        /// Порог "пора сжать": 200 тыс. или 80% окна, если окно меньше.
        var over: Bool { used >= min(SessionContext.compactHint, size.map { $0 * 4 / 5 } ?? .max) }
    }

    /// Контекст сессии Claude Code: токены из переписки, окно из файла promptsill. Окно в переписку не попадает,
    /// его знает только строка состояния, и promptsill пишет его в ~/.cache/promptsill/context/<сессия>.json.
    static func claude(_ sessionId: String) -> Usage? {
        guard let used = tokens(sessionId) else { return nil }
        let cache = ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? (NSHomeDirectory() as NSString).appendingPathComponent(".cache")
        let file = (cache as NSString).appendingPathComponent("promptsill/context/\(sessionId).json")
        let size = FileManager.default.contents(atPath: file)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["size"] as? Int
        return Usage(used: used, size: size.flatMap { $0 > 0 ? $0 : nil })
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
