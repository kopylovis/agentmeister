import Foundation

/// Вкладка глазами телефона (remote/PROTOCOL.md, раздел 8). Только то, что телефону нужно для списка:
/// без путей проекта, переменных окружения и id сессий.
struct RemoteTab: Equatable {
    var id: String
    var title: String
    var project: String
    /// claude, codex, agy или terminal.
    var agent: String
    /// waiting, busy, idle, exited или unknown (у Codex и Antigravity статуса нет).
    var status: String
    var direct: Bool
    var subscription: String?
    var exit: String?
    var strict: Bool
    /// Терминал и служебные вкладки: телефон их только смотрит.
    var readOnly: Bool

    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "title": title, "project": project, "agent": agent, "status": status,
                                  "direct": direct, "strict": strict, "readOnly": readOnly]
        if let subscription { out["sub"] = subscription }
        if let exit { out["exit"] = exit }
        return out
    }
}

/// Почему Mac не выполнил запрос телефона. Строка уходит телефону как есть.
enum RemoteRefusal: String, Error {
    case noTab = "no-tab"
    case readOnly = "read-only"
    case exited
    case badText = "bad-text"
    case badKey = "bad-key"
}

/// Откуда мост берет вкладки. В приложении это Workspace, в тестах подделка.
@MainActor
protocol RemoteTabSource: AnyObject {
    func remoteTabs() -> [RemoteTab]
    /// Видимый экран вкладки текстом, строки без хвостовых пробелов. nil: такой вкладки нет.
    func remoteScreen(_ id: String) -> [String]?
    func remoteSend(_ id: String, text: String) -> RemoteRefusal?
    func remoteKey(_ id: String, key: String) -> RemoteRefusal?
}

enum RemoteInput {
    /// Клавиши, которые телефон может нажать во вкладке агента.
    static let keys: [String: String] = ["esc": "\u{1b}", "ctrl-c": "\u{03}", "up": "\u{1b}[A", "down": "\u{1b}[B",
                                         "enter": "\r", "tab": "\t"]
    static let maxText = 16_000

    /// Текст запроса без управляющих символов, кроме перевода строки. Иначе телефон мог бы вписать ESC и
    /// управлять терминалом в обход списка клавиш. nil: пусто или слишком длинно.
    static func clean(_ text: String) -> String? {
        let scalars = text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.filter { s in
            s == "\n" || !(s.value < 0x20 || (0x7f...0x9f).contains(s.value))
        }
        let out = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty, out.utf8.count <= maxText else { return nil }
        return out
    }

    /// Что вписать в терминал: многострочный текст вставкой (bracketed paste), чтобы переводы строк не
    /// отправили его по частям, и Enter в конце.
    static func typed(_ text: String) -> String {
        text.contains("\n") ? "\u{1b}[200~" + text + "\u{1b}[201~\r" : text + "\r"
    }

    /// Экран не больше limit байт UTF-8: лишнее срезается сверху, низ экрана важнее.
    static func fit(_ lines: [String], limit: Int) -> [String] {
        var out = lines
        var size = out.reduce(0) { $0 + $1.utf8.count + 8 }
        while size > limit, !out.isEmpty { size -= out.removeFirst().utf8.count + 8 }
        return out
    }
}

@MainActor
extension Workspace: RemoteTabSource {
    /// Скрытая с телефона вкладка для телефона не существует.
    private func tab(_ id: String) -> TerminalTab? {
        guard !RemoteBridge.shared.hiddenTabs.contains(id) else { return nil }
        return tabs.first { $0.id.uuidString == id }
    }

    func remoteTabs() -> [RemoteTab] {
        let proxy = Backend.main?.state.proxy
        let hidden = RemoteBridge.shared.hiddenTabs
        return tabs.filter { !hidden.contains($0.id.uuidString) }.map { t in
            let s = t.spec
            let readOnly = s.terminal || s.utility != nil
            let status: String
            if !t.running { status = "exited" } else if readOnly { status = "idle" } else {
                switch t.status {
                case "waiting": status = "waiting"
                case "busy": status = "busy"
                case "idle", "shell": status = "idle"
                default: status = "unknown"
                }
            }
            let subs = proxy?.subscriptions ?? []
            let sub = s.proxied ? (s.subscription ?? (subs.count > 1 ? proxy?.current : nil)) : nil
            let exit = s.proxied ? (sub.flatMap { n in subs.first { $0.name == n }?.exit } ?? (s.subscription == nil ? proxy?.exit : nil)) : nil
            return RemoteTab(id: t.id.uuidString, title: t.title, project: s.projectName,
                             agent: s.terminal ? "terminal" : RouteTarget(s.agent).rawValue, status: status,
                             direct: !s.proxied, subscription: sub, exit: exit, strict: s.strictSandbox, readOnly: readOnly)
        }
    }

    func remoteScreen(_ id: String) -> [String]? {
        guard let t = tab(id) else { return nil }
        guard let viewport = t.view.terminalContentSnapshot(region: .viewport) else { return [] }
        let top = viewport.liveTopRow
        let rows = t.view.terminalContentSnapshot(region: .rows(top..<(top + viewport.dimensions.rows)))?.rows ?? viewport.rows
        var lines = rows.map { row in
            String(row.cells.map(\.text).joined().reversed().drop(while: \.isWhitespace).reversed())
        }
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines
    }

    private func agentTab(_ id: String) -> Result<TerminalTab, RemoteRefusal> {
        guard let t = tab(id) else { return .failure(.noTab) }
        if t.spec.terminal || t.spec.utility != nil { return .failure(.readOnly) }
        if !t.running { return .failure(.exited) }
        return .success(t)
    }

    func remoteSend(_ id: String, text: String) -> RemoteRefusal? {
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let t):
            guard let clean = RemoteInput.clean(text) else { return .badText }
            t.view.send(txt: RemoteInput.typed(clean))
            return nil
        }
    }

    func remoteKey(_ id: String, key: String) -> RemoteRefusal? {
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let t):
            guard let seq = RemoteInput.keys[key] else { return .badKey }
            t.view.send(txt: seq)
            return nil
        }
    }
}
