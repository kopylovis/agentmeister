import Foundation

// Поиск по перепискам того Mac и их чтение (`search`, `read`). Сессии скрытых вкладок не находятся и не читаются.

/// Найденная сессия.
struct RemoteFound: Equatable, Identifiable {
    struct Hit: Equatable {
        var role: String
        var text: String
    }

    var id: String
    var title: String
    /// claude или codex.
    var agent: String
    /// Имя папки, в которой она шла.
    var folder: String
    /// Проект из списка, в котором ее можно продолжить. nil: проекта больше нет.
    var project: String?
    var at: Int
    /// Сколько сообщений подошло.
    var count: Int
    var hits: [Hit]
    /// Вкладка, в которой она открыта.
    var tab: String?
    /// Идет в другом окне: продолжить нельзя.
    var elsewhere = false

    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "title": title, "agent": agent, "folder": folder, "at": at, "count": count,
                                  "hits": hits.map { ["role": $0.role, "text": $0.text] }]
        if let project { out["project"] = project }
        if let tab { out["tab"] = tab }
        if elsewhere { out["elsewhere"] = true }
        return out
    }

    fileprivate var cost: Int { RemoteDiff.cost(title + folder + hits.map(\.text).joined()) + 300 }
}

struct RemoteSearchResults: Equatable {
    var items: [RemoteFound]
    /// false: точного совпадения нет, это похожее.
    var exact = true

    static let maxQuery = 200

    /// Под предел сообщения канала.
    func fit(limit: Int = RemoteHost.screenLimit) -> RemoteSearchResults {
        var size = 0
        return .init(items: Array(items.prefix { size += $0.cost; return size <= limit }), exact: exact)
    }

    var json: [String: Any] { ["t": "found", "items": items.map(\.json), "exact": exact] }
}

/// Конец переписки.
struct RemoteTranscript: Equatable {
    struct Message: Equatable {
        /// Номер сообщения в переписке.
        var n: Int
        var role: String
        var at: Int?
        var text: String
    }

    var title: String
    var total: Int
    var messages: [Message]

    /// Не влезает, уходят старые: важнее, чем все кончилось.
    func fit(limit: Int = RemoteHost.screenLimit) -> RemoteTranscript {
        var out = self, size = 0
        out.messages = messages.reversed().prefix { size += RemoteDiff.cost($0.text) + 100; return size <= limit }.reversed()
        return out
    }

    var json: [String: Any] {
        ["t": "transcript", "title": title, "total": total, "messages": messages.map { m -> [String: Any] in
            var o: [String: Any] = ["n": m.n, "role": m.role, "text": m.text]
            if let at = m.at { o["at"] = at }
            return o
        }]
    }
}

extension Workspace {
    /// Сессии вкладок, скрытых от других устройств.
    private var hiddenSessions: Set<String> {
        let hidden = RemoteBridge.shared.hiddenTabs
        return Set(tabs.filter { hidden.contains($0.id.uuidString) }.compactMap(\.sessionId))
    }

    func remoteSearch(_ query: String) async -> Result<RemoteSearchResults, RemoteRefusal> {
        guard let found: SearchResults = await Backend.json(["app-state", "search", query]) else { return .failure(.failed) }
        guard let state = Backend.main?.state else { return .failure(.failed) }
        let hidden = hiddenSessions, open = remoteSessionTabs, elsewhere = remoteSessionsElsewhere
        func line(_ s: String, _ n: Int) -> String {
            String(s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(n))
        }
        let items = found.results.filter { !hidden.contains($0.id) }.map { r -> RemoteFound in
            // продолжить можно только то, что agentmeister знает как сессию этого проекта
            let saved = state.session(id: r.id), project = saved.flatMap { state.project(containing: $0.cwd) }
            return RemoteFound(id: r.id, title: line(r.title, 200), agent: (saved?.kind ?? .claude).rawValue,
                               folder: project?.name ?? (r.home as NSString).lastPathComponent, project: project.map { RemoteProject.id($0.path) },
                               at: Int(r.last ?? 0), count: r.count, hits: r.hits.prefix(3).map { .init(role: $0.role, text: line($0.snippet, 400)) },
                               tab: open[r.id], elsewhere: open[r.id] == nil && elsewhere.contains(r.id))
        }
        return .success(RemoteSearchResults(items: items, exact: found.exact).fit())
    }

    func remoteRead(_ session: String) async -> Result<RemoteTranscript, RemoteRefusal> {
        guard let found: SessionPreview = await Backend.json(["app-state", "read", session]) else { return .failure(.failed) }
        // agentmeister находит сессию и по началу id: сверяем то, что нашлось, а не то, что просили
        guard let id = found.id, id == session, !hiddenSessions.contains(id), let messages = found.messages else { return .failure(.gone) }
        return .success(RemoteTranscript(title: String((found.title ?? "").prefix(200)), total: found.total ?? messages.count, messages: messages.map {
            .init(n: $0.at, role: $0.role, at: $0.time.map { Int($0) }, text: $0.text)
        }).fit())
    }
}
