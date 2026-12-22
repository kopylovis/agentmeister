import Foundation

/// Что разрешено устройству (PROTOCOL.md, раздел 8). Выбирают на этом Mac, в phones.json лежит только не полный доступ.
enum RemoteAccess: String, CaseIterable, Decodable {
    /// Все, что умеет приложение на телефоне.
    case all
    /// Смотреть вкладки, отвечать на запросы и вопросы, писать в открытые вкладки.
    case answer
    /// Только push.
    case alerts

    /// Уровень, которого этот Mac не знает, записал он новее: до обновления устройство получает только уведомления.
    init(stored: String?) { self = stored.map { RemoteAccess(rawValue: $0) ?? .alerts } ?? .all }

    init(from decoder: Decoder) throws { self.init(stored: try decoder.singleValueContainer().decode(String.self)) }

    /// Устройство настраивает само себя.
    private static let own: Set = ["hello", "push", "alerts", "rekey"]
    private static let view: Set = ["tabs", "screen", "screen-watch", "preview", "subtask", "approvals", "projects", "sessions", "history", "commands",
                                    "notes", "notes-read", "status", "project", "changes", "diff", "parallel-runs", "search", "read", "icon"]
    private static let reply: Set = ["approval", "send", "translate", "choice-key", "card-key"]
    /// Возможности из hello, без которых приложение прячет свои кнопки. Старое приложение про access не знает, но эти поля понимает.
    private static let abilities: Set = ["restart", "queueEdit", "models", "subtaskStop", "parallel", "direct", "newFiles", "moveToClaude", "openReq"]

    func allows(_ msg: [String: Any]) -> Bool {
        guard self != .all, let type = msg["t"] as? String else { return true }
        if Self.own.contains(type) { return true }
        guard self == .answer else { return false }
        switch type {
        // файл к запросу в открытую вкладку, а не к новой сессии
        case "file": return msg["project"] == nil
        // клавишей отвечают на вопрос на экране: метку сверит сам key. Без метки это управление агентом
        case "key": return msg["mark"] is String
        default: return Self.view.contains(type) || Self.reply.contains(type)
        }
    }

    func hello(_ out: [String: Any]) -> [String: Any] {
        var out = out
        out["access"] = rawValue
        switch self {
        case .all: return out
        case .answer: return out.filter { !Self.abilities.contains($0.key) }
        case .alerts: return out.filter { ["t", "v", "name", "alerts", "at", "access"].contains($0.key) }
        }
    }

    func title(_ l: L) -> String {
        switch self {
        case .all: l.t("Все", "Everything")
        case .answer: l.t("Смотреть и отвечать", "View and answer")
        case .alerts: l.t("Только уведомления", "Notifications only")
        }
    }

    func detail(_ l: L) -> String {
        switch self {
        case .all: l.t("Новые сессии, режимы, закрытие вкладок, браузер", "New sessions, modes, closing tabs, browser")
        case .answer: l.t("Вкладки, ответы на запросы и сообщения агентам", "Tabs, answers to requests and messages to agents")
        case .alerts: l.t("Push без вкладок и ответов", "Push without tabs and answers")
        }
    }
}

/// Что делали с этим Mac телефоны и другие Mac: журнал в закрытой папке удаленного доступа. Текст запросов сюда не
/// попадает, только куда он ушел.
struct RemoteJournal {
    enum What: String, Codable { case wrote, allowed, denied, answered, opened, closed, mode, updated, restarted, browser }

    struct Entry: Codable, Equatable {
        var at: Double
        var phone: String
        var what: What
        /// Проект или название вкладки.
        var place: String?
        /// Что разрешили, какой режим переключили.
        var text: String?
        /// Новая сессия мимо proxy.
        var direct: Bool?
    }

    static let fileName = "journal.json"
    /// Столько записей у каждого устройства: старый телефон, который молчит, не вытесняют остальные.
    static let kept = 50
    var dir = RemoteStore.dir

    func entries() -> [Entry] {
        guard let data = FileManager.default.contents(atPath: (dir as NSString).appendingPathComponent(Self.fileName)) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }

    /// Последние действия устройства, новые первыми.
    func entries(of phone: String) -> [Entry] { entries().filter { $0.phone == phone }.reversed() }

    func add(_ entry: Entry) {
        var all = entries()
        // одно и то же подряд, например переписка в одной вкладке, занимает одну строку с последним временем
        if let i = all.lastIndex(where: { $0.phone == entry.phone }), entry.what == .wrote || entry.what == .browser,
           all[i].what == entry.what, all[i].place == entry.place { all.remove(at: i) }
        all.append(entry)
        if all.filter({ $0.phone == entry.phone }).count > Self.kept, let i = all.firstIndex(where: { $0.phone == entry.phone }) { all.remove(at: i) }
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? RemoteStore.write(Self.fileName, data, dir: dir)
    }
}

extension RemoteJournal.Entry {
    func line(_ l: L) -> String {
        let place = place ?? l.t("вкладке без проекта", "a tab without a project"), text = text ?? ""
        return switch what {
        case .wrote: l.t("написал в \(place)", "wrote to \(place)")
        case .allowed: l.t("разрешил \(text)", "allowed \(text)")
        case .denied: l.t("запретил \(text)", "denied \(text)")
        case .answered: l.t("ответил на вопрос в \(place)", "answered a question in \(place)")
        case .opened: direct == true ? l.t("открыл прямую сессию в \(place)", "opened a direct session in \(place)")
            : l.t("открыл сессию в \(place)", "opened a session in \(place)")
        case .closed: l.t("закрыл вкладку \(text)", "closed the tab \(text)")
        case .mode: l.t("переключил режим \(text)", "switched the mode \(text)")
        case .updated: l.t("обновил Agentmeister", "updated Agentmeister")
        case .restarted: l.t("перезапустил Agentmeister", "restarted Agentmeister")
        case .browser: l.t("открыл браузер через этот Mac", "opened the browser through this Mac")
        }
    }

    func when(_ l: L) -> String {
        let date = Date(timeIntervalSince1970: at)
        let time = Date.FormatStyle(locale: l.locale)
        return Calendar.current.isDateInToday(date) ? date.formatted(time.hour().minute()) : date.formatted(time.day().month().hour().minute())
    }
}
