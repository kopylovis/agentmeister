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
    /// Сколько секунд шел законченный ход. Только для другого Mac: там свой порог «уведомлять о ходе дольше».
    var took: Int?
    /// Ход закончен, но сессия чего-то ждет ("ждет 1 команду"). Другому Mac: заголовок он пишет сам.
    var waits: String?
    /// То же началом текста для телефона: "Ход закончен, ждет 1 команду. ".
    var lead = ""
    /// Ход оборвался: событие в силе, пока вкладка так и стоит (RemoteHost.inForce). На телефон не уходит.
    var failed = false

    /// Пауза держится по этому ключу на каждый телефон: один вид по одной вкладке (или одному запросу) раз в минуту.
    var quietKey: String { kind + "/" + (rid ?? tab ?? "") }

    var json: [String: Any] {
        var out: [String: Any] = ["title": Self.clip(title, 120), "project": Self.clip(project, 60), "agent": agent,
                                  "text": Self.clip(lead + text, Self.textLimit), "at": Int(at)]
        if let tab { out["tab"] = tab }
        if let ask { out["ask"] = ask }
        // по нему телефон открывает сам запрос и убирает уведомление, когда на него ответили в другом месте
        if kind == "approval", let rid { out["rid"] = rid }
        return out
    }

    /// Сообщение `alert` другому Mac по каналу: те же поля, что внутри box, время точное, по нему досылают пропущенное.
    var alert: [String: Any] {
        var out = json
        out["t"] = "alert"
        out["kind"] = kind
        out["at"] = at
        out["text"] = Self.clip(text, Self.textLimit)
        if let took { out["took"] = took }
        if let waits { out["waits"] = Self.clip(waits, 120) }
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

    /// box не длиннее [limit] знаков: ретранслятор (relay.py PUSH_BOX_RE) молча выбрасывает PUSH_BOX длиннее 2048.
    /// Длинный текст и название кириллицей туда не влезали, тогда они короче. nil: не влезает и так, или ключа нет.
    func sealed(key: String?, fitting limit: Int) -> String? {
        for (text, title) in [(Self.textLimit, 120), (250, 120), (120, 60), (0, 40)] {
            var e = self
            e.text = Self.clip(self.text, max(text, 1))
            if text == 0 { e.text = "" }
            e.title = Self.clip(self.title, title)
            guard let box = e.sealed(key: key) else { return nil }
            if box.count <= limit { return box }
        }
        return nil
    }

    /// Обратное к sealed: так телефон читает box. Здесь для тестов.
    static func open(_ box: String, key: String, kind: String) -> [String: Any]? {
        guard let raw = Data(b64u: key), let data = Data(b64u: box),
              let sealed = try? AES.GCM.SealedBox(combined: data),
              let body = try? AES.GCM.open(sealed, using: SymmetricKey(data: raw), authenticating: aad(kind)) else { return nil }
        return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    }

    /// Текст в push: телефон показывает его развернутым. 500 знаков с остальными полями и шифром укладываются
    /// в 4 КБ данных FCM даже кириллицей.
    static let textLimit = 500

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
                               project: tab?.project ?? a.project, agent: tab?.agent ?? "claude", ask: a.kind, text: text, rid: a.rid)
    }

    /// Агент ждет ответа или закончил ход. reply: начало его последнего ответа, чтобы было видно, чем кончился ход.
    static func status(_ kind: String, tab: RemoteTab, reply: String? = nil, took: Int? = nil) -> RemotePushEvent {
        RemotePushEvent(kind: kind, tab: tab.id, title: tab.title, project: tab.project, agent: tab.agent,
                        text: reply.map { clipMarkdown($0) } ?? "", took: took)
    }

    /// Ответ агента для уведомления: без жирного и заголовков markdown, строки через пробел.
    static func clipMarkdown(_ s: String) -> String {
        let plain = s.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return clip(plain, textLimit)
    }
}
