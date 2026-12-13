import CryptoKit
import Foundation

/// Событие для push на телефон (remote/PROTOCOL.md, раздел «Push»). Вид идет открыто, остальное только внутри
/// box: AES-256-GCM ключом push этого телефона. Google и ретранслятор текста не видят.
struct RemotePushEvent: Equatable {
    /// approval, waiting или done.
    var kind: String
    var tab: String?
    var title = ""
    var project = ""
    var agent = "claude"
    /// У approval: permission, question или plan.
    var ask: String?
    var text = ""
    var at = Date().timeIntervalSince1970
    /// Запрос разрешения: у разных запросов одной вкладки своя пауза.
    var rid: String?

    /// Пауза держится по этому ключу на каждый телефон: один вид по одной вкладке (или одному запросу) раз в минуту.
    var quietKey: String { kind + "/" + (rid ?? tab ?? "") }

    var json: [String: Any] {
        var out: [String: Any] = ["title": Self.clip(title, 120), "project": Self.clip(project, 60), "agent": agent,
                                  "text": Self.clip(text, 200), "at": Int(at)]
        if let tab { out["tab"] = tab }
        if let ask { out["ask"] = ask }
        return out
    }

    static func aad(_ kind: String) -> Data { Data("agentmeister-push/1".utf8) + Data([0]) + Data(kind.utf8) }

    /// box для телефона с ключом push (base64url 32 байт). nil: ключа нет или он кривой.
    func sealed(key: String?) -> String? {
        guard let key, let raw = Data(b64u: key), raw.count == 32,
              let body = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]),
              let box = try? AES.GCM.seal(body, using: SymmetricKey(data: raw), authenticating: Self.aad(kind)),
              let combined = box.combined else { return nil }
        return combined.b64u
    }

    /// Обратное к sealed: так телефон читает box. Здесь для тестов.
    static func open(_ box: String, key: String, kind: String) -> [String: Any]? {
        guard let raw = Data(b64u: key), let data = Data(b64u: box),
              let sealed = try? AES.GCM.SealedBox(combined: data),
              let body = try? AES.GCM.open(sealed, using: SymmetricKey(data: raw), authenticating: aad(kind)) else { return nil }
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    static func clip(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return one.count <= n ? one : String(one.prefix(n - 1)) + "…"
    }

    /// Новый запрос разрешения, вопрос или план. tab: вкладка запроса, если она открыта.
    static func approval(_ a: RemoteApproval, tab: RemoteTab?) -> RemotePushEvent {
        let text: String
        switch a.kind {
        case "question":
            let qs = (try? JSONSerialization.jsonObject(with: Data(a.text.utf8))) as? [[String: Any]]
            text = qs?.first?["question"] as? String ?? ""
        case "plan":
            text = ""
        default:
            let first = a.text.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
            text = a.tool + ": " + (first.isEmpty ? a.note : first)
        }
        return RemotePushEvent(kind: "approval", tab: a.tab, title: tab?.title ?? a.title,
                               project: tab?.project ?? a.project, agent: "claude", ask: a.kind, text: text, rid: a.rid)
    }

    /// Агент ждет ответа или закончил ход.
    static func status(_ kind: String, tab: RemoteTab) -> RemotePushEvent {
        RemotePushEvent(kind: kind, tab: tab.id, title: tab.title, project: tab.project, agent: tab.agent)
    }
}
