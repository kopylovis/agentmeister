import Darwin
import Foundation

/// Статус сессий Ori Code. Хуков у Ori нет, зато его сервер маршрута (~/.ori/agent/am/<маршрут>/ori.sock, его
/// поднимает agentmeister --harness ori) отдает сессию по HTTP через unix-сокет. Приложение спрашивает само:
/// раз в 2 секунды и только у идущих вкладок Ori. Сокет без пароля, но он в папке пользователя с правами 0600.
enum OriStatus {
    /// Папка серверов маршрутов. AGENTMEISTER_ORI_DIR подменяет ~/.ori, как у CLI.
    static var routesDir: String {
        let home = ProcessInfo.processInfo.environment["AGENTMEISTER_ORI_DIR"]
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".ori")
        return (home as NSString).appendingPathComponent("agent/am")
    }

    /// Статус вкладки из статуса сессии Ori: идет ход, ждет ответа (ask_user) или свободна. Иное nil.
    static func tabStatus(_ ori: String?) -> String? {
        switch ori {
        case "in_progress": return "busy"
        case "requires_action": return "waiting"
        case "idle": return "idle"
        default: return nil
        }
    }

    /// Сокеты серверов всех маршрутов, у которых есть папка.
    static func sockets(in dir: String = routesDir) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return names.sorted().map { (dir as NSString).appendingPathComponent("\($0)/ori.sock") }
            .filter { FileManager.default.fileExists(atPath: $0) }
    }

    /// Сессия на сервере: статус, текущая модель и сколько она уже стоила в долларах.
    struct Session: Equatable {
        let status: String
        var model: String? = nil
        var cost: Double? = nil
        /// Основной тред сессии: в нем переписка и последний ответ.
        var thread: String? = nil
    }

    /// (сокет, сессия) sid: сначала сокет, где она нашлась в прошлый раз, потом остальные маршруты.
    /// Сессия переезжает между маршрутами, поэтому найденный сокет только подсказка.
    static func lookup(_ sid: String, known: String?, in dir: String = routesDir) -> (socket: String, status: String, session: Session)? {
        let candidates = (known.map { [$0] } ?? []) + sockets(in: dir).filter { $0 != known }
        for socket in candidates {
            guard let body = get(socket, "/v1/agents/sessions/\(sid)"), let session = session(from: body) else { continue }
            return (socket, session.status, session)
        }
        return nil
    }

    static func session(from body: Data) -> Session? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let s = object["session"] as? [String: Any] ?? object
        guard let status = s["status"] as? String else { return nil }
        let totals = s["usage_totals"] as? [String: Any]
        return Session(status: status, model: s["active_model"] as? String, cost: (totals?["cost"] as? NSNumber)?.doubleValue,
                       thread: s["default_thread_id"] as? String)
    }

    /// Последний ответ ассистента в треде, для push о готовом ходе. nil, если ответа нет.
    static func lastReply(_ socketPath: String, sid: String, thread: String) -> String? {
        guard let body = get(socketPath, "/v1/agents/sessions/\(sid)/threads/\(thread)/items?limit=10&order=desc") else { return nil }
        return lastReply(fromItems: body)
    }

    static func lastReply(fromItems body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        for item in object["data"] as? [[String: Any]] ?? []
        where item["type"] as? String == "message" && item["role"] as? String == "assistant" {
            let text = (item["content"] as? [[String: Any]] ?? [])
                .filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return nil
    }

    /// Поле status сессии: ответ бывает {"session": {...}} или сама сессия.
    static func status(from body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        let session = object["session"] as? [String: Any] ?? object
        return session["status"] as? String
    }

    /// Тело ответа 200 из сырого HTTP-ответа, иначе nil. Сервер Ori отвечает с content-length и закрывает
    /// соединение после ответа (Connection: close), поэтому тело это все после заголовков.
    static func body(of response: Data) -> Data? {
        guard let split = response.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: response[..<split.lowerBound], encoding: .utf8),
              let line = head.split(separator: "\r\n", maxSplits: 1).first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/1."), parts[1] == "200" else { return nil }
        return response[split.upperBound...]
    }

    /// Вопрос, которого ждет сессия (ask_user): токен ожидания, тред и вопросы с вариантами.
    struct Wait: Equatable {
        struct Question: Equatable {
            let id: String
            let text: String
            let header: String?
            let options: [String]
        }
        let token: String
        let thread: String
        let questions: [Question]
    }

    /// Вопрос сессии из снимка ее потока событий: документ core.run, поле waits. Только там он и есть.
    static func wait(_ socketPath: String, _ sid: String) -> Wait? {
        guard let line = firstEvent(socketPath, "/v1/agents/sessions/\(sid)/events") else { return nil }
        return wait(fromSnapshot: line)
    }

    static func wait(fromSnapshot data: Data) -> Wait? {
        guard let snap = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let docs = snap["documents"] as? [[String: Any]] else { return nil }
        for doc in docs where doc["kind"] as? String == "core.run" {
            let thread = (doc["scope"] as? [String: Any])?["thread_id"] as? String
            for w in (doc["value"] as? [String: Any])?["waits"] as? [[String: Any]] ?? [] {
                guard let token = w["wait_token"] as? String, let thread,
                      let prompt = w["prompt"] as? [String: Any], prompt["type"] as? String == "ask_user" else { continue }
                let questions = (prompt["questions"] as? [[String: Any]] ?? []).compactMap { q -> Wait.Question? in
                    guard let id = q["id"] as? String, let text = q["question"] as? String else { return nil }
                    let options = (q["options"] as? [[String: Any]] ?? []).compactMap { $0["label"] as? String }
                    return Wait.Question(id: id, text: text, header: q["header"] as? String, options: options)
                }
                if !questions.isEmpty { return Wait(token: token, thread: thread, questions: questions) }
            }
        }
        return nil
    }

    /// Ответ на вопрос сессии: по варианту на каждый вопрос. true, если сервер принял ответ.
    static func answer(_ socketPath: String, sid: String, wait: Wait, answers: [String: String]) -> Bool {
        let body: [String: Any] = ["payload": ["type": "answered",
                                               "answers": answers.mapValues { ["selected": [$0]] }]]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return false }
        return request(socketPath, method: "POST", "/v1/agents/sessions/\(sid)/threads/\(wait.thread)/waits/\(wait.token)/resolve",
                       body: data) != nil
    }

    /// Данные первого события потока (строка data: …): поток идет кусками (chunked) и не кончается, поэтому
    /// читаем, пока не соберется первое событие, и закрываем соединение.
    static func firstEvent(_ socketPath: String, _ path: String, timeout: Int = 3) -> Data? {
        guard let fd = connect(socketPath, timeout: timeout) else { return nil }
        defer { close(fd) }
        let request = Array("GET \(path) HTTP/1.1\r\nHost: ori\r\nAccept: text/event-stream\r\n\r\n".utf8)
        guard request.withUnsafeBytes({ write(fd, $0.baseAddress, request.count) }) == request.count else { return nil }
        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while raw.count < streamLimit {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            raw.append(buffer, count: n)
            switch stream(raw) {
            case .event(let event): return event
            case .broken: return nil
            case .more: continue
            }
        }
        return nil
    }

    /// Больше этого из потока событий не читаем.
    static let streamLimit = 8_000_000

    /// Что получилось из прочитанного: событие, его начало или ответ, в котором события уже не будет.
    enum Stream: Equatable { case event(Data), more, broken }

    /// Первое событие из сырого ответа: статус 200, тело при chunked собирается из кусков. Сокет могла подставить и
    /// чужая сессия, поэтому размерам кусков веры нет: отрицательный или огромный уронил бы приложение.
    static func stream(_ raw: Data) -> Stream {
        guard let split = raw.range(of: Data("\r\n\r\n".utf8)) else { return .more }
        guard let head = String(data: raw[..<split.lowerBound], encoding: .utf8),
              head.hasPrefix("HTTP/1.1 200") || head.hasPrefix("HTTP/1.0 200") else { return .broken }
        var body = Data()
        if head.lowercased().contains("transfer-encoding: chunked") {
            var i = split.upperBound
            while let lineEnd = raw[i...].range(of: Data("\r\n".utf8)) {
                guard let size = Int(String(decoding: raw[i..<lineEnd.lowerBound], as: UTF8.self)
                    .split(separator: ";").first ?? "", radix: 16), (0...streamLimit).contains(size) else { return .broken }
                if size == 0 { break }
                let start = lineEnd.upperBound
                guard raw.count >= start + size + 2 else { break }  // кусок еще не дочитан
                body.append(raw[start..<start + size])
                i = start + size + 2
            }
        } else {
            body = raw[split.upperBound...]
        }
        let text = String(decoding: body, as: UTF8.self)
        guard let event = text.range(of: "\n\n") else { return .more }
        for line in text[..<event.lowerBound].split(separator: "\n") where line.hasPrefix("data:") {
            return .event(Data(line.dropFirst(5).drop(while: { $0 == " " }).utf8))
        }
        return .broken
    }

    private static func connect(_ socketPath: String, timeout: Int) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var noSigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { close(fd); return nil }
        return fd
    }

    /// GET по unix-сокету с таймаутом. Тело ответа 200, иначе nil: сервера нет, сессии нет или ответ не тот.
    static func get(_ socketPath: String, _ path: String, timeout: Int = 2) -> Data? {
        request(socketPath, method: "GET", path, timeout: timeout)
    }

    /// Запрос по unix-сокету с таймаутом. Тело ответа 200, иначе nil.
    static func request(_ socketPath: String, method: String, _ path: String, body: Data? = nil, timeout: Int = 2) -> Data? {
        guard let fd = connect(socketPath, timeout: timeout) else { return nil }
        defer { close(fd) }
        var head = "\(method) \(path) HTTP/1.1\r\nHost: ori\r\nConnection: close\r\n"
        if let body { head += "Content-Type: application/json\r\nContent-Length: \(body.count)\r\n" }
        let request = Array((head + "\r\n").utf8) + Array(body ?? Data())
        guard request.withUnsafeBytes({ write(fd, $0.baseAddress, request.count) }) == request.count else { return nil }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while response.count < 4_000_000 {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            response.append(buffer, count: n)
        }
        return Self.body(of: response)
    }
}

/// Расход ключа OpenRouter с сервера Ori: за день, неделю, месяц и лимит, если он стоит на ключе.
struct OriUsage: Decodable, Equatable {
    let available: Bool
    var usage: Double? = nil
    var usage_daily: Double? = nil
    var usage_weekly: Double? = nil
    var usage_monthly: Double? = nil
    var limit: Double? = nil
    var limit_remaining: Double? = nil

    static func load() async -> OriUsage {
        await Task.detached(priority: .utility) {
            guard case .success(let data) = Backend.run(["--harness", "ori", "usage"]),
                  let usage = try? JSONDecoder().decode(OriUsage.self, from: data) else { return OriUsage(available: false) }
            return usage
        }.value
    }

    static func money(_ value: Double) -> String { value < 0.01 && value > 0 ? String(format: "$%.4f", value) : String(format: "$%.2f", value) }

    /// "сегодня $0.12 · неделя $1.40 · месяц $3.05 · осталось $6.95 из $10.00"
    func summary(_ l: L) -> String {
        var parts: [String] = []
        if let d = usage_daily { parts.append(l.t("сегодня ", "today ") + Self.money(d)) }
        if let w = usage_weekly { parts.append(l.t("неделя ", "week ") + Self.money(w)) }
        if let m = usage_monthly { parts.append(l.t("месяц ", "month ") + Self.money(m)) }
        if let left = limit_remaining, let limit {
            parts.append(l.t("осталось \(Self.money(left)) из \(Self.money(limit))", "\(Self.money(left)) of \(Self.money(limit)) left"))
        }
        return parts.isEmpty ? l.t("нет данных", "no data") : parts.joined(separator: " · ")
    }
}
