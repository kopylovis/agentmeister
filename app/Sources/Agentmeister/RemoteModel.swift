import Foundation

/// Модель, на которой работает вкладка (remote/PROTOCOL.md, `screen`, поле `model`).
struct RemoteModel: Equatable {
    /// "Opus 5.6", "GPT-6.3-Astra".
    let name: String
    /// Усилие, если известно: low, medium, high.
    var effort: String?

    var json: [String: Any] {
        var out: [String: Any] = ["name": name]
        if let effort { out["effort"] = effort }
        return out
    }

    init(name: String, effort: String? = nil) {
        self.name = name
        self.effort = effort
    }

    init?(wire o: [String: Any]) {
        guard let name = RemoteMacHello.clean(o["name"] as? String) else { return nil }
        self.init(name: name, effort: RemoteMacHello.clean(o["effort"] as? String))
    }
}

/// Модель на выбор: `id` уходит в model-set.
struct RemoteModelItem: Equatable, Identifiable {
    let id: String
    let name: String
    /// Вкладка сейчас на ней.
    var on = false

    var json: [String: Any] { on ? ["id": id, "name": name, "on": true] : ["id": id, "name": name] }

    init(id: String, name: String, on: Bool = false) {
        self.id = id
        self.name = name
        self.on = on
    }

    init?(wire o: [String: Any]) {
        guard let id = o["id"] as? String, !id.isEmpty, id.count <= 100, let name = RemoteMacHello.clean(o["name"] as? String) else { return nil }
        self.init(id: id, name: name, on: o["on"] as? Bool ?? false)
    }
}

/// Ответ на models: модели и уровни усилия нынешней. Уровней нет: модель их не знает или тот Mac старый.
struct RemoteModelList: Equatable {
    var items: [RemoteModelItem] = []
    var efforts: [String] = []

    var json: [String: Any] {
        var out: [String: Any] = ["items": items.map(\.json)]
        if !efforts.isEmpty { out["efforts"] = efforts }
        return out
    }

    init(items: [RemoteModelItem] = [], efforts: [String] = []) {
        self.items = items
        self.efforts = efforts
    }

    init(wire o: [String: Any]) {
        items = (o["items"] as? [[String: Any]] ?? []).prefix(40).compactMap(RemoteModelItem.init(wire:))
        for case let level as String in (o["efforts"] as? [Any] ?? []).prefix(12) where RemoteModels.isEffort(level) && !efforts.contains(level) { efforts.append(level) }
    }
}

/// Какая модель у вкладки Claude Code и Codex и какой командой ее сменить.
enum RemoteModels {
    // MARK: Claude Code

    /// Псевдонимы /model: Claude Code сам ставит за ними последнюю версию.
    static let claude = [RemoteModelItem(id: "fable", name: "Fable"), .init(id: "opus", name: "Opus"),
                         .init(id: "sonnet", name: "Sonnet"), .init(id: "haiku", name: "Haiku")]

    /// claude-opus-5-6 это "Opus 5.6". Незнакомый id остается как есть.
    static func claudeName(_ id: String) -> String {
        let plain = id.replacingOccurrences(of: #"\[[^\]]*\]$"#, with: "", options: .regularExpression)
        if let alias = claude.first(where: { $0.id == plain }) { return alias.name }
        guard let m = plain.wholeMatch(of: #/claude-([a-z]+)-(\d{1,2})(?:-(\d{1,2}))?(?:-\d{8})?/#) else { return plain }
        return m.1.prefix(1).uppercased() + m.1.dropFirst() + " " + m.2 + (m.3.map { "." + $0 } ?? "")
    }

    /// Строка переписки, которая говорит о модели: ответ агента или вывод /model после смены.
    static func claudeLine(_ raw: Data) -> RemoteModel? {
        let reply = TranscriptBytes.contains(raw, "\"assistant\"")
        guard reply || TranscriptBytes.contains(raw, "Set model to"),
              let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], o["isSidechain"] as? Bool != true else { return nil }
        let message = o["message"] as? [String: Any]
        switch o["type"] as? String {
        case "assistant":
            // <synthetic>: сообщение самого Claude Code, например об ошибке
            guard let id = message?["model"] as? String, !id.isEmpty, !id.hasPrefix("<") else { return nil }
            return RemoteModel(name: claudeName(id), effort: o["effort"] as? String)
        case "user", "system":
            guard let text = (message?["content"] ?? o["content"]) as? String,
                  let m = text.prefixMatch(of: #/<local-command-stdout>Set model to `([^`]+)`/#) else { return nil }
            return RemoteModel(name: m.1.replacingOccurrences(of: " (default)", with: ""))
        default: return nil
        }
    }

    /// Вывод /effort после смены: "Set effort level to high (saved as your default for new sessions): …".
    static func claudeEffortLine(_ raw: Data) -> String? {
        guard TranscriptBytes.contains(raw, "Set effort level to"),
              let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], o["isSidechain"] as? Bool != true,
              ["user", "system"].contains(o["type"] as? String),
              let text = ((o["message"] as? [String: Any])?["content"] ?? o["content"]) as? String,
              let m = text.prefixMatch(of: #/<local-command-stdout>Set effort level to ([a-z]+)\b/#) else { return nil }
        return String(m.1)
    }

    /// Модель по переписке с конца. Усилие, выбранное после последнего ответа, новее того, что записано в ответе.
    static func claude(in path: String) -> RemoteModel? {
        var effort: String?
        return SessionContext.lastMatch(in: path, limit: 4 << 20) { raw -> RemoteModel? in
            if effort == nil, let set = claudeEffortLine(raw) { effort = set }
            guard var model = claudeLine(raw) else { return nil }
            model.effort = effort ?? model.effort
            return model
        }
    }

    static func claude(_ sessionId: String?, home: String = LoginEnvironment.claudeHome) -> RemoteModel? {
        if let found = sessionId.flatMap(SessionContext.file).flatMap(claude(in:)) { return found }
        // в новой сессии ответов еще нет: модель по умолчанию из настроек, если ее выбирали
        let file = (home as NSString).appendingPathComponent("settings.json")
        let settings = FileManager.default.contents(atPath: file).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return (settings?["model"] as? String).flatMap { $0.isEmpty || $0 == "default" ? nil : RemoteModel(name: claudeName($0)) }
    }

    // MARK: Codex

    struct CodexModel: Equatable {
        let slug: String
        let name: String
        let efforts: [String]
    }

    /// Модели из ~/.codex/models_cache.json в порядке меню Codex, без скрытых.
    static func codexCatalog(_ data: Data) -> [CodexModel] {
        let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (o?["models"] as? [[String: Any]] ?? []).filter { $0["visibility"] as? String == "list" }
            .sorted { ($0["priority"] as? Int ?? .max) < ($1["priority"] as? Int ?? .max) }
            .compactMap { m in
                // имя уходит в командную строку Codex
                guard let slug = m["slug"] as? String, slug.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9._\/-]{0,99}/#) != nil else { return nil }
                let levels = (m["supported_reasoning_levels"] as? [[String: Any]] ?? []).compactMap { $0["effort"] as? String }
                return CodexModel(slug: slug, name: m["display_name"] as? String ?? slug, efforts: levels)
            }
    }

    @MainActor private static var catalog: (at: Date, models: [CodexModel])?

    @MainActor static func codexCatalog() -> [CodexModel] {
        let file = (LoginEnvironment.codexHome as NSString).appendingPathComponent("models_cache.json")
        guard let at = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date else { return [] }
        if let catalog, catalog.at == at { return catalog.models }
        let models = FileManager.default.contents(atPath: file).map { codexCatalog($0) } ?? []
        catalog = (at, models)
        return models
    }

    struct CodexNow: Equatable {
        let model: RemoteModel
        let fast: Bool
    }

    /// Строка под полем Codex: "GPT-6-Sol medium fast · ~/project". Она меняется сразу после /model.
    static func codexFooter(_ lines: [String], _ models: [CodexModel]) -> CodexNow? {
        for line in lines.reversed().lazy.filter({ !$0.allSatisfy(\.isWhitespace) }).prefix(4) {
            guard let dot = line.range(of: " · ") else { continue }
            let head = line[..<dot.lowerBound].trimmingCharacters(in: .whitespaces)
            // GPT-6-Sol начало имени GPT-6-Sol-Max: берем самое длинное
            let known = models.filter { head == $0.name || head.hasPrefix($0.name + " ") }.max { $0.name.count < $1.name.count }
            guard let known else { continue }
            let words = head.dropFirst(known.name.count).split(separator: " ").map(String.init)
            return CodexNow(model: RemoteModel(name: known.name, effort: words.first { known.efforts.contains($0) }), fast: words.contains("fast"))
        }
        return nil
    }

    /// Строка rollout с настройками треда или хода.
    static func codexLine(_ raw: Data, _ models: [CodexModel]) -> CodexNow? {
        guard TranscriptBytes.contains(raw, "\"thread_settings_applied\"") || TranscriptBytes.contains(raw, "\"turn_context\""),
              let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any], let payload = o["payload"] as? [String: Any] else { return nil }
        let settings: [String: Any]
        if o["type"] as? String == "turn_context" { settings = payload }
        else if payload["type"] as? String == "thread_settings_applied", let s = payload["thread_settings"] as? [String: Any] { settings = s }
        else { return nil }
        guard let slug = settings["model"] as? String, !slug.isEmpty else { return nil }
        return CodexNow(model: RemoteModel(name: models.first { $0.slug == slug }?.name ?? slug,
                                           effort: (settings["reasoning_effort"] ?? settings["effort"]) as? String),
                        fast: settings["service_tier"] as? String == "priority")
    }

    static func codex(_ threadId: String?, screen: [String], models: [CodexModel]) -> CodexNow? {
        if let shown = codexFooter(screen, models) { return shown }
        guard let path = threadId.flatMap(SessionContext.codexFile) else { return nil }
        return SessionContext.lastMatch(in: path, limit: 4 << 20) { codexLine($0, models) }
    }

    // MARK: Усилие

    /// Уровень уходит в командную строку агента.
    static func isEffort(_ s: String) -> Bool { s.wholeMatch(of: #/[a-z]{1,16}/#) != nil }

    /// Уровни /effort у модели по таблице из документации Claude Code (model-config). Без версии ("Opus" из настроек)
    /// или пока модель неизвестна, все: лишний уровень Claude Code сам опустит до ближайшего.
    static func claudeEfforts(_ name: String?) -> [String] {
        let all = ["low", "medium", "high", "xhigh", "max"]
        guard let name, !claude.contains(where: { $0.name == name }) else { return all }
        guard let m = name.wholeMatch(of: #/(Fable|Opus|Sonnet|Haiku) (\d+)(?:\.(\d+))?/#), let major = Int(m.2) else { return [] }
        let version = (major, m.3.flatMap { Int($0) } ?? 0)
        switch m.1 {
        case "Fable": return all
        case "Haiku": return version >= (5, 5) ? all : []
        default:
            if version == (4, 6) { return all.filter { $0 != "xhigh" } }
            return version >= (m.1 == "Opus" ? (4, 7) : (5, 0)) ? all : []
        }
    }

    static func efforts(agent: String, now: RemoteModel?, codex: [CodexModel]) -> [String] {
        switch agent {
        case "claude": claudeEfforts(now?.name)
        case "codex": codex.first { $0.name == now?.name }?.efforts.filter(isEffort) ?? []
        default: []
        }
    }

    /// Команда, которая меняет только усилие. nil: такого уровня у нынешней модели нет.
    static func effortCommand(agent: String, effort: String, now: CodexNow?, claude: RemoteModel?, codex: [CodexModel]) -> String? {
        guard efforts(agent: agent, now: agent == "claude" ? claude : now?.model, codex: codex).contains(effort) else { return nil }
        if agent == "claude" { return "/effort " + effort }
        guard let now, let model = codex.first(where: { $0.name == now.model.name }) else { return nil }
        return command(agent: agent, id: model.slug, now: CodexNow(model: RemoteModel(name: model.name, effort: effort), fast: now.fast), codex: codex)
    }

    // MARK: Смена

    /// Список моделей агента с отметкой у текущей.
    static func items(agent: String, now: RemoteModel?, codex: [CodexModel]) -> [RemoteModelItem] {
        let all = agent == "claude" ? claude : agent == "codex" ? codex.map { RemoteModelItem(id: $0.slug, name: $0.name) } : []
        return all.map { item in
            let on = now.map { agent == "claude" ? $0.name.split(separator: " ").first.map(String.init) == item.name : $0.name == item.name } ?? false
            return RemoteModelItem(id: item.id, name: item.name, on: on)
        }
    }

    /// Команда для поля агента. nil: такой модели в списке нет.
    /// Codex без --speed включает быстрый режим с повышенным расходом, а без --reasoning ставит усилие модели по
    /// умолчанию, поэтому передаем то, что во вкладке сейчас.
    static func command(agent: String, id: String, now: CodexNow?, codex: [CodexModel]) -> String? {
        if agent == "claude" { return claude.contains { $0.id == id } ? "/model " + id : nil }
        guard agent == "codex", let model = codex.first(where: { $0.slug == id }) else { return nil }
        let effort = now?.model.effort.flatMap { model.efforts.contains($0) ? " --reasoning=" + $0 : nil } ?? ""
        return "/model " + id + effort + " --speed=" + (now?.fast == true ? "priority" : "standard")
    }

    @MainActor private static var memo: [String: (at: Date, model: RemoteModel?)] = [:]
    /// До этого времени модель вкладки не запоминаем: ее только что сменили.
    @MainActor private static var changing: [String: Date] = [:]

    /// Переписку читаем не чаще раза в 10 секунд на вкладку, а сразу после смены каждый раз.
    @MainActor static func memoized(_ key: String, now: Date = Date(), _ make: () -> RemoteModel?) -> RemoteModel? {
        if let until = changing[key], until > now { return make() }
        if let m = memo[key], now.timeIntervalSince(m.at) < RemoteMeter.refresh { return m.model }
        let model = make()
        memo = memo.filter { now.timeIntervalSince($0.value.at) < 600 }
        memo[key] = (now, model)
        return model
    }

    @MainActor static func changed(_ key: String, now: Date = Date()) {
        memo[key] = nil
        changing = changing.filter { $0.value > now }
        changing[key] = now.addingTimeInterval(8)
    }
}
