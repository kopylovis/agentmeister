import CryptoKit
import Foundation

/// Заметка Heads up или You should know от Claude Code для телефона (remote/PROTOCOL.md, `notes`). Их показывает
/// встроенный плагин you-should-know карточкой в сессии, agentmeister собирает историю (HeadsUpStore).
struct RemoteNote: Equatable {
    var id: String
    /// "Heads up" или "You should know".
    var tag: String
    var headline: String
    var project: String
    /// Вкладка сессии заметки, если она открыта и видна телефону.
    var tab: String?
    /// Секунды Unix, когда заметку показали.
    var at: Int
    /// Пояснение Learn more (markdown), если на карточке его открывали.
    var detail: String?
    /// Прочли: нажали кнопку на карточке, открыли лист заметок на этом Mac, с телефона или другого Mac.
    var read: Bool
    var times: Int

    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "tag": tag, "headline": headline, "project": project, "at": at, "read": read, "times": times]
        if let tab { out["tab"] = tab }
        if let detail { out["detail"] = detail }
        return out
    }

    static func id(_ ts: Double?, _ headline: String) -> String {
        SHA256.hash(data: Data("\(ts ?? 0)|\(headline)".utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func from(_ e: HeadsUpData.Entry, tab: String?, read: Bool = false) -> RemoteNote {
        RemoteNote(id: id(e.ts, e.headline), tag: e.tag ?? "Heads up", headline: String(e.headline.prefix(600)),
                   project: e.project ?? "", tab: tab, at: Int(untrusted: e.ts ?? 0) ?? 0, detail: e.detail.map { String($0.prefix(3000)) },
                   read: read || e.detail != nil || e.read == true, times: e.times ?? 1)
    }

    /// Новые первыми, не больше [count] и [limit] байт: сначала теряются пояснения старых, потом сами старые.
    static func fit(_ notes: [RemoteNote], count: Int = 60, limit: Int = 44_000) -> [RemoteNote] {
        var out = Array(notes.prefix(count))
        func size() -> Int { out.reduce(0) { $0 + $1.headline.utf8.count + ($1.detail?.utf8.count ?? 0) + $1.project.utf8.count + 160 } }
        var i = out.count - 1
        while size() > limit, i >= 0 {
            out[i].detail = nil
            i -= 1
        }
        while size() > limit, !out.isEmpty { out.removeLast() }
        return out
    }
}
