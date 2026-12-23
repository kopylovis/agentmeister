import Foundation

extension Int {
    /// Целая часть числа из чужого файла: кэш может писать сессия в песочнице. nil: в Int оно не влезает, а обычный Int()
    /// на таком роняет приложение.
    init?(untrusted value: Double) { self.init(exactly: value.rounded(.towardZero)) }
}

/// Контекст сессии и лимиты подписки для экрана вкладки на телефоне (remote/PROTOCOL.md, `screen`, поле `meter`).
/// Контекст свой у каждой вкладки, лимиты общие на аккаунт агента.
struct RemoteMeter: Equatable {
    struct Limit: Equatable {
        /// five_hour, seven_day или seven_day_fable.
        let kind: String
        /// Сколько окна израсходовано, 0–100.
        let used: Double
        /// Когда окно сбросится, секунды Unix; 0, если неизвестно.
        let resets: Int

        var json: [String: Any] {
            var out: [String: Any] = ["kind": kind, "used": used]
            if resets > 0 { out["resets"] = resets }
            return out
        }
    }

    var context: SessionContext.Usage?
    var limits: [Limit] = []

    var isEmpty: Bool { context == nil && limits.isEmpty }

    var json: [String: Any] {
        var out: [String: Any] = [:]
        if let c = context {
            var ctx: [String: Any] = ["used": c.used]
            if let size = c.size { ctx["size"] = size }
            out["context"] = ctx
        }
        if !limits.isEmpty { out["limits"] = limits.map(\.json) }
        return out
    }

    static let windows = ["five_hour", "seven_day", "seven_day_fable"]
    /// Как часто пересчитывать: переписку и файлы лимитов читаем не чаще раза в 10 секунд на вкладку.
    static let refresh: TimeInterval = 10

    /// Окна из словаря вида {five_hour: {used_percentage, resets_at}}. Окно, которое уже сбросилось, не берем:
    /// его процент устарел, а нового еще никто не сообщил.
    static func parse(_ dict: [String: Any], now: Date) -> [Limit] {
        windows.compactMap { key in
            guard let w = dict[key] as? [String: Any], let used = number(w["used_percentage"]), (0...100).contains(used) else { return nil }
            let resets = number(w["resets_at"]).flatMap { Int(untrusted: $0) } ?? 0
            // окно уже сбросилось, а нового Claude Code еще не сообщил: новое окно пустое, полоска на телефоне не
            // пропадает, а стоит на нуле без времени сброса
            if resets > 0, Double(resets) <= now.timeIntervalSince1970 { return Limit(kind: key, used: 0, resets: 0) }
            return Limit(kind: key, used: used, resets: resets)
        }
    }

    /// Лимиты Claude. Свежие promptsill сохраняет из строки состояния в ~/.cache/promptsill/limits.json; если файла
    /// нет (старый promptsill) или последний /usage новее, берем лимиты из ~/.claude.json, их кэширует сам Claude Code.
    static func claudeLimits(cache: String = cacheHome, claudeConfig: String = claudeConfigFile, now: Date = Date()) -> [Limit] {
        let file = (cache as NSString).appendingPathComponent("promptsill/limits.json")
        let live = read(file)
        let liveAt = live.flatMap { number($0["updated_at"]) } ?? 0
        var usage: [String: Any] = [:]
        var usageAt = 0.0
        if let config = read(claudeConfig), let cached = config["cachedUsageUtilization"] as? [String: Any],
           let u = cached["utilization"] as? [String: Any] {
            usageAt = (number(cached["fetchedAtMs"]) ?? 0) / 1000
            for key in windows {
                guard let w = u[key] as? [String: Any], let pct = number(w["utilization"]) else { continue }
                var row: [String: Any] = ["used_percentage": pct]
                if let iso = w["resets_at"] as? String, let date = isoDate(iso) { row["resets_at"] = date.timeIntervalSince1970 }
                usage[key] = row
            }
        }
        // свежий источник главный, а окно, которого в нем нет (после сброса Claude Code его не присылает), берем из
        // другого: старое окно там уже сбросилось и покажется пустым
        let (main, other) = live.map { liveAt >= usageAt ? ($0, usage) : (usage, $0) } ?? (usage, [:])
        var merged = other
        for (key, value) in main where windows.contains(key) { merged[key] = value }
        return parse(merged, now: now)
    }

    /// Лимиты Codex из rollout треда: последнее событие token_count с rate_limits. Окно узнаем по длине: 300 минут
    /// это 5 часов, 10080 неделя; primary бывает и недельным.
    static func codexLimits(_ threadId: String, now: Date = Date()) -> [Limit] {
        guard let path = SessionContext.codexFile(threadId) else { return [] }
        let found: [String: Any]? = SessionContext.lastMatch(in: path, limit: 4 << 20) { raw in
            guard TranscriptBytes.contains(raw, "\"rate_limits\""),
                  let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
                  let payload = o["payload"] as? [String: Any], payload["type"] as? String == "token_count",
                  let rate = payload["rate_limits"] as? [String: Any] else { return nil }
            if let id = rate["limit_id"] as? String, id != "codex" { return nil }
            return rate
        }
        return codexWindows(found ?? [:], now: now)
    }

    static func codexWindows(_ rate: [String: Any], now: Date) -> [Limit] {
        var dict: [String: Any] = [:]
        for name in ["primary", "secondary"] {
            guard let w = rate[name] as? [String: Any], let minutes = number(w["window_minutes"]) else { continue }
            let key = minutes == 300 ? "five_hour" : minutes == 10080 ? "seven_day" : nil
            guard let key, let used = number(w["used_percent"]) else { continue }
            var row: [String: Any] = ["used_percentage": used]
            if let r = number(w["resets_at"]) { row["resets_at"] = r }
            dict[key] = row
        }
        return parse(dict, now: now)
    }

    static var cacheHome: String {
        ProcessInfo.processInfo.environment["XDG_CACHE_HOME"] ?? (NSHomeDirectory() as NSString).appendingPathComponent(".cache")
    }

    /// ~/.claude.json, или .claude.json в CLAUDE_CONFIG_DIR, если он задан: там его ищет сам claude.
    static var claudeConfigFile: String {
        let home = LoginEnvironment.claudeHome
        let standard = (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
        return home == standard ? standard + ".json" : (home as NSString).appendingPathComponent(".claude.json")
    }

    private static func read(_ path: String) -> [String: Any]? {
        FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    private static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        return n.doubleValue
    }

    /// 2026-12-10T12:59:59.909211+00:00: доли секунды срезаем, ISO8601DateFormatter больше трех знаков не читает.
    static func isoDate(_ s: String) -> Date? {
        let plain = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: plain)
    }

    @MainActor private static var memo: [String: (at: Date, meter: RemoteMeter)] = [:]

    /// Последний подсчет для ключа, если ему меньше [refresh] секунд, иначе новый.
    @MainActor static func memoized(_ key: String, now: Date = Date(), _ make: () -> RemoteMeter) -> RemoteMeter {
        if let m = memo[key], now.timeIntervalSince(m.at) < refresh { return m.meter }
        let meter = make()
        memo = memo.filter { now.timeIntervalSince($0.value.at) < 600 }
        memo[key] = (now, meter)
        return meter
    }
}
