import Foundation

/// Режимы agentmeister на Mac и обновление приложения (remote/PROTOCOL.md, `status`): другой Mac показывает их внизу
/// своей боковой панели и переключает.
struct RemoteStatus: Equatable {
    struct Update: Equatable {
        enum State: String { case idle, checking, current, found, failed }
        /// Что стоит сейчас.
        var version: String
        var state: State = .idle
        /// Новая версия, о которой сказала проверка.
        var found: String?
        /// Скачанная версия ждет перезапуска.
        var ready: String?
        /// Найденная скачивается сама. false: поставить ее можно только на том Mac.
        var auto = true

        var json: [String: Any] {
            var out: [String: Any] = ["version": version, "state": state.rawValue, "auto": auto]
            if let found { out["found"] = found }
            if let ready { out["ready"] = ready }
            return out
        }
    }

    /// Режим и включен ли он. Чего в ответе нет, того на Mac нет.
    var modes: [String: Bool] = [:]
    /// nil: сборка обновляется не через Sparkle.
    var update: Update?

    var json: [String: Any] {
        var out: [String: Any] = ["modes": modes]
        if let update { out["update"] = update.json }
        return out
    }

    init(modes: [String: Bool] = [:], update: Update? = nil) {
        self.modes = modes
        self.update = update
    }

    /// Ответ другого Mac. Незнакомый режим не показываем: подписи для него нет.
    init(wire o: [String: Any]) {
        for (name, on) in o["modes"] as? [String: Any] ?? [:] where SidebarFooter.order.contains(name) { modes[name] = on as? Bool }
        guard let u = o["update"] as? [String: Any], let version = Self.version(u["version"]) else { return }
        update = Update(version: version, state: (u["state"] as? String).flatMap(Update.State.init) ?? .idle,
                        found: Self.version(u["found"]), ready: Self.version(u["ready"]), auto: u["auto"] as? Bool ?? true)
    }

    private static func version(_ value: Any?) -> String? {
        guard let s = value as? String, (1...32).contains(s.count),
              s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) }) else { return nil }
        return s
    }
}
