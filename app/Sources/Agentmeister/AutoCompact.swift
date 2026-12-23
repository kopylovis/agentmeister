import Foundation

/// На каком числе токенов Claude Code сам сожмет разговор. Прямо он этого нигде не пишет, поэтому считаем по его правилам
/// из code.claude.com/docs/en/model-config: окно сжатия минус запас на пересказ. На окне 1M без настроек окно сжатия
/// 400K, и сжатие идет около 367K, с /autocompact 1M около 967K.
enum AutoCompact: Equatable {
    case at(Int)
    case off

    /// Запас: 20 тыс. на пересказ и 13 тыс. до него.
    static let reserve = 33_000

    /// settings: файлы настроек от главного к запасному (local проекта, проект, пользователь).
    static func claude(size: Int, model: String?, settings: [[String: Any]], env: [String: String]) -> AutoCompact {
        // переменные из env в настройках Claude Code ставит себе сам
        let env = settings.reversed().reduce(env) { all, file in
            all.merging((file["env"] as? [String: Any] ?? [:]).mapValues { "\($0)" }) { _, new in new }
        }
        func on(_ key: String) -> Bool { ["1", "true", "yes", "on"].contains(env[key]?.lowercased() ?? "") }
        if on("DISABLE_COMPACT") || on("DISABLE_AUTO_COMPACT") { return .off }
        if settings.lazy.compactMap({ $0["autoCompactEnabled"] as? Bool }).first == false { return .off }

        var window = env["CLAUDE_CODE_AUTO_COMPACT_WINDOW"].flatMap(tokens)
        if window == nil {
            // в одном файле окно модели важнее общего
            for file in settings {
                let models = file["modelSettings"] as? [String: Any] ?? [:]
                let mine = model.flatMap { m in models.first { base($0.key) == base(m) }?.value as? [String: Any] }
                guard let value = mine?["autoCompactWindow"] ?? file["autoCompactWindow"] else { continue }
                window = tokens("\(value)")
                break
            }
        }
        let limit = min(window ?? standard(size: size, model: model), size)
        var mark = limit - reserve
        if let percent = env["CLAUDE_AUTOCOMPACT_PCT_OVERRIDE"].flatMap(Double.init), (1...100).contains(percent) {
            mark = min(mark, Int(Double(limit) * percent / 100))
        }
        return .at(max(0, mark))
    }

    /// Окно сжатия без настроек: у моделей с родным окном 1M это 400K, у прежних все окно модели.
    private static func standard(size: Int, model: String?) -> Int {
        let old = model.map { base($0).contains(#/(opus|sonnet)-4-[0-6](\D|$)|haiku-4|claude-3/#) } ?? false
        return size >= 1_000_000 && !old ? 400_000 : size
    }

    private static func base(_ model: String) -> String { model.replacingOccurrences(of: "[1m]", with: "").lowercased() }

    /// "400000", "400k", "1M". "auto" и непонятное: nil.
    static func tokens(_ text: String) -> Int? {
        guard let m = text.trimmingCharacters(in: .whitespaces).lowercased().wholeMatch(of: #/(\d+(?:\.\d+)?)([km]?)/#), let n = Double(m.output.1) else { return nil }
        let value = n * (m.output.2 == "k" ? 1_000 : m.output.2 == "m" ? 1_000_000 : 1)
        // меньше 100K Claude Code не принимает
        return value >= 100_000 && value < 1e9 ? Int(value) : nil
    }

    /// model_auto_compact_token_limit из config.toml Codex. Без него отметку выбирает сам Codex, и мы ее не знаем.
    static func codex(_ config: String) -> AutoCompact? {
        config.firstMatch(of: #/(?m)^\s*model_auto_compact_token_limit\s*=\s*([\d_]+)/#)
            .flatMap { Int($0.output.1.replacingOccurrences(of: "_", with: "")) }.map(AutoCompact.at)
    }
}

/// Что меню контекста показывает о сессии кроме токенов.
struct ContextFacts: Equatable {
    var compact: AutoCompact?
    /// Размер файла переписки в байтах.
    var file: Int?

    static func read(_ spec: LaunchSpec, session: String, size: Int?) -> ContextFacts {
        let codex = spec.agent == .codex
        let path = codex ? SessionContext.codexFile(session) : SessionContext.file(session)
        let bytes = path.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0))?[.size] as? Int }
        if codex {
            let config = (LoginEnvironment.codexHome as NSString).appendingPathComponent("config.toml")
            return ContextFacts(compact: (try? String(contentsOfFile: config, encoding: .utf8)).flatMap(AutoCompact.codex), file: bytes)
        }
        guard let size else { return ContextFacts(file: bytes) }
        // выключатель из /config прежних версий лежит в .claude.json
        let claudeState = LoginEnvironment.shared["CLAUDE_CONFIG_DIR"]?.isEmpty == false
            ? LoginEnvironment.claudeHome + "/.claude.json" : NSHomeDirectory() + "/.claude.json"
        let files = [spec.projectPath + "/.claude/settings.local.json", spec.projectPath + "/.claude/settings.json",
                     LoginEnvironment.claudeHome + "/settings.json", claudeState]
        let settings = files.compactMap { FileManager.default.contents(atPath: $0) }
            .compactMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return ContextFacts(compact: .claude(size: size, model: SessionContext.model(session), settings: settings, env: LoginEnvironment.shared), file: bytes)
    }
}
