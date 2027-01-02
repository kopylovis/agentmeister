import Foundation

/// Что сказать телефонам и другим Mac о ходах агентов: сравнивает вкладки двух соседних опросов (RemoteBridge.wake).
/// «Готово» уходит на опрос позже: чем кончился ход, ответом или ошибкой, хук записывает чуть позже, чем меняется статус.
struct RemoteTurns {
    private var status: [String: String] = [:]
    /// С каких пор агент вкладки работает: другому Mac в уведомлении о конце хода нужно, сколько он шел.
    private var busySince: [String: Date] = [:]
    /// Ход кончился в прошлый опрос: сколько он шел.
    private var ended: [String: Int?] = [:]
    /// Время обрыва, о котором уже сказали.
    private var told: [String: Double] = [:]

    /// asked: вкладки, о чьем новом запросе разрешения уже есть свое событие.
    mutating func step(_ tabs: [RemoteTab], asked: Set<String>, now: Date, l: L, reply: (String) -> String?) -> [RemotePushEvent] {
        var events: [RemotePushEvent] = []
        let was = status, over = ended
        ended = [:]
        for tab in tabs {
            let id = tab.id, before = was[id]
            if tab.status == "busy", before != "busy", before != "waiting" || busySince[id] == nil {
                // запрос разрешения ход не прерывает, отсчет идет дальше
                busySince[id] = now
            }
            if let failed = tab.failed {
                // вкладка только появилась в списке: обрыв старый, о нем на Mac уже видно
                if let before = told[id] ?? (was[id] == nil ? failed.at : nil), before == failed.at {
                    told[id] = failed.at
                    continue
                }
                told[id] = failed.at
                events.append(.failed(tab, failed, l))
                continue
            }
            // ждет из-за запроса разрешения: о нем уже есть свой push
            // и когда ход успел кончиться опросом раньше: план Codex спрашивает уже после хода
            if before == "busy" || over[id] != nil, tab.status == "waiting", !asked.contains(id) { events.append(.status("waiting", tab: tab, reply: reply(id))) }
            if before == "busy", tab.status == "idle" { ended[id] = .some(busySince[id].map { Int(now.timeIntervalSince($0)) }) }
            if let took = over[id], tab.status == "idle" {
                var event = RemotePushEvent.status("done", tab: tab, reply: reply(id), took: took)
                if let waits = tab.waits?.text {
                    event.waits = waits
                    event.lead = l.t("Ход закончен, ", "Turn finished, ") + waits + ". "
                }
                events.append(event)
            }
        }
        status = Dictionary(tabs.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        busySince = busySince.filter { status[$0.key] != nil }
        told = told.filter { status[$0.key] != nil }
        return events
    }
}

extension RemotePushEvent {
    /// Ход оборвался. Вид waiting знают и старые телефоны: вкладка ждет человека, а почему, сказано в тексте.
    static func failed(_ tab: RemoteTab, _ failed: RemoteTab.Failed, _ l: L) -> RemotePushEvent {
        var event = status("waiting", tab: tab, reply: l.t("Ход оборвался: ", "Turn cut off: ") + failed.text)
        event.failed = true
        return event
    }
}
