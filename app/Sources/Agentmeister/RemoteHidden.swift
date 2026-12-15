import Foundation

/// Что скрыто от телефона и другого Mac: вкладки и переписки, которые в них шли. Переписка остается скрытой и после
/// закрытия вкладки, иначе ее нашел бы поиск. Показать ее снова: продолжить на этом Mac и показать вкладку.
struct RemoteHidden: Equatable {
    struct Tab {
        var id: String
        var session: String?
    }

    private(set) var tabs: Set<String> = []
    /// Сессия и вкладка, в которой она шла последней.
    private(set) var sessions: [String: String] = [:]

    init(tabs: Set<String> = [], sessions: [String: String] = [:]) {
        self.tabs = tabs
        self.sessions = sessions
    }

    mutating func set(_ tab: String, _ on: Bool, open: [Tab]) {
        if on {
            tabs.insert(tab)
        } else {
            // после /clear у вкладки их несколько: показываем все. Завершенная вкладка той же сессии показывается вместе
            // с ней, иначе она скрыла бы ее снова
            let shown = Set(sessions.filter { $0.value == tab }.keys).union(open.filter { $0.id == tab }.compactMap(\.session))
            tabs.remove(tab)
            tabs.subtract(open.filter { $0.session.map(shown.contains) == true }.map(\.id))
            sessions = sessions.filter { !shown.contains($0.key) }
        }
        // закрытые вкладки из списка выпадают, их сессии остаются
        tabs.formIntersection(open.map(\.id))
        sync(open)
    }

    /// Запомнить сессии скрытых вкладок. Скрытую сессию продолжили в новой вкладке: скрыта и она.
    mutating func sync(_ open: [Tab]) {
        guard !tabs.isEmpty || !sessions.isEmpty else { return }
        for t in open {
            guard let session = t.session, tabs.contains(t.id) || sessions[session] != nil else { continue }
            tabs.insert(t.id)
            sessions[session] = t.id
        }
    }
}
