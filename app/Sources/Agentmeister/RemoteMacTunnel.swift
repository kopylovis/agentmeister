import Foundation
import Network

/// Выход браузера на том Mac: номер потока, пояс, язык и страна.
struct RemoteWebOpened: Equatable {
    var sid: Int
    var zone: String?
    var language: String?
    var exit: String?
    /// Сколько байт тот Mac держит в пути без подтверждения. nil: старый Mac, подтверждений он не знает.
    var window: Int?
}

enum RemoteWebEvent: Equatable { case data(Data), closed }

/// Браузер через proxy другого Mac (remote/PROTOCOL.md, «Браузер через proxy»). Окно браузера ходит через этот
/// локальный proxy на 127.0.0.1, а он каждое соединение гонит потоком по каналу до mihomo на том Mac. Слушает, только
/// пока окно браузера открыто.
@MainActor
final class RemoteMacTunnel {
    /// В base64 с JSON кусок помещается в одно сообщение Noise.
    nonisolated static let chunk = 24 * 1024
    static let startTimeout: TimeInterval = 70
    /// Столько соединение думает над первым запросом. Чужие, которые молчат, не копятся.
    static let headTimeout: TimeInterval = 15

    /// Логин и пароль локального proxy. Порт на 127.0.0.1 видят все программы этого Mac, а пароль знает только окно
    /// браузера: без него поток до того Mac не открывается.
    let user = "agentmeister"
    let password = Data.random(24).b64u

    let macName: String
    /// Подписка вкладки, "" каскад.
    let via: String
    /// Выход, который назвал тот Mac.
    private(set) var route: RemoteWebOpened?
    /// Сеанс с тем Mac. nil: окно им больше не управляет.
    private let session: () -> RemoteMacSession?
    private var listener: NWListener?
    private var port: Int?
    private var streams: [ObjectIdentifier: NWConnection] = [:]

    var running: Bool { port != nil }

    init(macName: String, via: String, session: @escaping () -> RemoteMacSession?) {
        self.macName = macName
        self.via = via
        self.session = session
    }

    /// Открыть и закрыть пробный поток: без него об отказе того Mac (`web-off`, `no-proxy`) сказали бы только
    /// сломанные страницы.
    func probe() async throws {
        guard let s = session() else { throw RemoteMacError.refused("away") }
        let opened = try await s.webOpen(via: via)
        s.webClose(opened.sid)
        route = opened
    }

    /// Порт локального proxy.
    func start() async throws -> Int {
        // без сессий тот Mac сначала поднимает mihomo и проверяет страну выхода
        let deadline = Date().addingTimeInterval(Self.startTimeout)
        while true {
            do {
                try await probe()
                break
            } catch RemoteMacError.refused("proxy-starting") where Date() < deadline {
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        if let port { return port }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let l = try NWListener(using: parameters)
        l.newConnectionHandler = { [weak self] c in MainActor.assumeIsolated { self?.serve(c) } }
        let ready: Int = try await withCheckedThrowingContinuation { done in
            var waiting = true
            l.stateUpdateHandler = { [weak l] state in
                guard waiting else { return }
                switch state {
                case .ready:
                    waiting = false
                    done.resume(returning: Int(l?.port?.rawValue ?? 0))
                case .failed(let e), .waiting(let e):
                    waiting = false
                    done.resume(throwing: e)
                case .cancelled:
                    waiting = false
                    done.resume(throwing: CancellationError())
                default: break
                }
            }
            l.start(queue: .main)
        }
        // окно успели закрыть и открыть снова, и второй запуск был быстрее
        if let port {
            l.cancel()
            return port
        }
        listener = l
        port = ready
        return ready
    }

    func stop() {
        listener?.cancel()
        listener = nil
        port = nil
        streams.values.forEach { $0.cancel() }
        streams = [:]
    }

    private func serve(_ c: NWConnection) {
        let id = ObjectIdentifier(c)
        streams[id] = c
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: MainActor.assumeIsolated { _ = self?.streams.removeValue(forKey: id) }
            default: break
            }
        }
        c.start(queue: .main)
        Task {
            guard let first = await admit(c, id), let s = session(), let opened = await open(s, id) else { return c.cancel() }
            // пока поток открывался, окно закрыли
            guard streams[id] != nil else { return s.webClose(opened.sid) }
            s.webListen(opened.sid) { event in
                switch event {
                case .data(let data):
                    c.send(content: data, completion: .contentProcessed { error in
                        guard error == nil, opened.window != nil else { return }
                        Task { @MainActor in s.webAck(opened.sid, data.count) }
                    })
                // закрываем после того, как уйдет все отправленное раньше
                case .closed: c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
                }
            }
            s.webSend(opened.sid, first) { [weak self] in self?.receive(c, s, opened.sid) }
        }
    }

    /// Начало первого запроса соединения. С паролем: эти байты без строки `Proxy-Authorization`, тот Mac и сайты ее не
    /// видят. Дальше шапок для proxy нет: WebKit всегда приходит с CONNECT (httpCONNECTProxy), и по http тоже. Без него WebKit получает 407 и приходит снова уже с паролем, а чужая программа уходит ни с чем.
    private func admit(_ c: NWConnection, _ id: ObjectIdentifier) async -> Data? {
        let alarm = Task { [weak self] in
            try await Task.sleep(for: .seconds(Self.headTimeout))
            if self?.streams[id] === c { c.cancel() }
        }
        defer { alarm.cancel() }
        var got = Data()
        while got.count < Self.chunk {
            guard let more = await Self.read(c, Self.chunk - got.count) else { return nil }
            got.append(more)
            switch RemoteProxyHead(got, user: user, password: password) {
            case nil: continue
            case .admitted(let first): return first
            case .denied:
                let answer = "HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm=\"Agentmeister\"\r\n"
                    + "Content-Length: 0\r\nConnection: close\r\n\r\n"
                await withCheckedContinuation { done in
                    c.send(content: Data(answer.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in done.resume() })
                }
                return nil
            }
        }
        return nil
    }

    private static func read(_ c: NWConnection, _ limit: Int) async -> Data? {
        await withCheckedContinuation { done in
            c.receive(minimumIncompleteLength: 1, maximumLength: limit) { data, _, _, _ in done.resume(returning: data?.isEmpty == false ? data : nil) }
        }
    }

    /// Страница открывает соединений больше, чем тот Mac держит потоков: лишние ждут, пока освободится место.
    private func open(_ s: RemoteMacSession, _ id: ObjectIdentifier) async -> RemoteWebOpened? {
        for _ in 0..<40 {
            do {
                return try await s.webOpen(via: via)
            } catch RemoteMacError.refused(let code) where code == "busy" || code == "proxy-starting" {
                try? await Task.sleep(for: .milliseconds(250))
                guard streams[id] != nil else { return nil }
            } catch {
                return nil
            }
        }
        return nil
    }

    private func receive(_ c: NWConnection, _ s: RemoteMacSession, _ sid: Int) {
        c.receive(minimumIncompleteLength: 1, maximumLength: Self.chunk) { [weak self] data, _, done, error in
            MainActor.assumeIsolated {
                let ended = done || error != nil
                // следующий кусок читаем, когда тот Mac успел принять прежние
                if let data, !data.isEmpty { s.webSend(sid, data) { [weak self] in if !ended { self?.receive(c, s, sid) } } }
                guard !ended, self != nil else {
                    s.webClose(sid)
                    c.cancel()
                    return
                }
                if data?.isEmpty != false { self?.receive(c, s, sid) }
            }
        }
    }
}

/// Шапка первого запроса к локальному proxy. nil: пустой строки еще нет.
enum RemoteProxyHead: Equatable {
    /// Пароль верный. Байты запроса без него.
    case admitted(Data)
    case denied

    init?(_ got: Data, user: String, password: String) {
        guard let end = got.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        func isAuth(_ line: String) -> Bool { line.split(separator: ":", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() == "proxy-authorization" }
        // latin1 хранит каждый байт как есть
        let lines = (String(data: got[got.startIndex..<end.lowerBound], encoding: .isoLatin1) ?? "").components(separatedBy: "\r\n")
        let expected = Data("\(user):\(password)".utf8).base64EncodedString()
        let ok = lines.dropFirst().filter(isAuth).contains { line in
            let value = line.drop { $0 != ":" }.dropFirst().split(separator: " ")
            return value.count == 2 && value[0].lowercased() == "basic" && value[1] == expected
        }
        guard ok, let head = lines.filter({ !isAuth($0) }).joined(separator: "\r\n").data(using: .isoLatin1) else {
            self = .denied
            return
        }
        self = .admitted(head + got[end.lowerBound...])
    }
}
