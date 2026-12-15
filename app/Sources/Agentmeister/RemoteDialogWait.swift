import Foundation

/// Диалог Claude Code на экране виден раньше, чем приходит запрос разрешения от хука. Пока тот может прийти, диалог
/// кнопками не показываем: иначе они на секунду появляются и меняются на карточку разрешения прямо под курсором.
/// То же после ответа, пока Claude Code еще не стер диалог.
struct RemoteDialogWait {
    static let limit: TimeInterval = 1.5
    /// Экран не спрашивали дольше: тот же диалог считаем новым.
    static let forget: TimeInterval = 10

    private struct Seen {
        var dialog: RemoteChoice
        var since: Date
        var last: Date
    }
    private var tabs: [String: Seen] = [:]

    enum Verdict: Equatable { case show, wait, started }

    /// dialog: что на экране сейчас. nil, если диалога нет или его показывает карточка разрешения.
    mutating func check(_ tab: String, _ dialog: RemoteChoice?, now: Date = Date()) -> Verdict {
        guard let dialog else {
            tabs[tab] = nil
            return .show
        }
        guard var seen = tabs[tab], seen.dialog == dialog, now.timeIntervalSince(seen.last) < Self.forget else {
            tabs[tab] = Seen(dialog: dialog, since: now, last: now)
            return .started
        }
        seen.last = now
        tabs[tab] = seen
        return now.timeIntervalSince(seen.since) >= Self.limit ? .show : .wait
    }
}
