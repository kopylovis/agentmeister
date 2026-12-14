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

    /// (сокет, статус Ori) сессии sid: сначала сокет, где она нашлась в прошлый раз, потом остальные маршруты.
    /// Сессия переезжает между маршрутами, поэтому найденный сокет только подсказка.
    static func lookup(_ sid: String, known: String?, in dir: String = routesDir) -> (socket: String, status: String)? {
        let candidates = (known.map { [$0] } ?? []) + sockets(in: dir).filter { $0 != known }
        for socket in candidates {
            guard let body = get(socket, "/v1/agents/sessions/\(sid)"), let status = status(from: body) else { continue }
            return (socket, status)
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

    /// GET по unix-сокету с таймаутом. Тело ответа 200, иначе nil: сервера нет, сессии нет или ответ не тот.
    static func get(_ socketPath: String, _ path: String, timeout: Int = 2) -> Data? {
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
        defer { close(fd) }
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        var noSigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        let request = Array("GET \(path) HTTP/1.1\r\nHost: ori\r\nConnection: close\r\n\r\n".utf8)
        guard request.withUnsafeBytes({ write(fd, $0.baseAddress, request.count) }) == request.count else { return nil }
        var response = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        while response.count < 4_000_000 {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { break }
            response.append(buffer, count: n)
        }
        return body(of: response)
    }
}
