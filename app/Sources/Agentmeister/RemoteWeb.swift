import Foundation
import Network

/// Браузер телефона через proxy (remote/PROTOCOL.md, «Браузер через proxy»): WebView в приложении ходит через
/// локальный proxy телефона, а тот гонит каждое соединение потоком по каналу до HTTP-порта mihomo на Mac. CONNECT
/// и обычные запросы разбирает сам mihomo, Mac только перекладывает байты. Выключен, пока его не включили в настройках.
struct RemoteWebRoute: Equatable {
    var port: Int
    /// Пояс и язык страны выхода: телефон подменяет пояс в страницах, как встроенное окно браузера на Mac.
    var zone: String?
    var language: String?
    var exit: String?

    var json: [String: Any] {
        var out: [String: Any] = [:]
        if let zone { out["zone"] = zone }
        if let language { out["language"] = language }
        if let exit { out["exit"] = exit }
        return out
    }
}

/// Поток одного соединения браузера: байты в обе стороны.
@MainActor
protocol RemoteWebStream: AnyObject {
    /// sent зовется, когда байты ушли дальше.
    func send(_ data: Data, sent: @escaping @MainActor () -> Void)
    /// Не читать дальше, пока не позовут с false.
    func pause(_ on: Bool)
    func close()
}

/// Откуда мост берет маршрут браузера и как подключается к mihomo. В приложении RemoteWeb, в тестах подделка.
@MainActor
protocol RemoteWebSource: AnyObject {
    func webRoute(via: String?) -> Result<RemoteWebRoute, RemoteRefusal>
    /// То же, но без единой сессии через proxy сначала поднимает mihomo. Отвечает один раз.
    func webRoute(via: String?, done: @escaping @MainActor (Result<RemoteWebRoute, RemoteRefusal>) -> Void)
    func connect(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) -> RemoteWebStream
}

extension RemoteWebSource {
    func webRoute(via: String?, done: @escaping @MainActor (Result<RemoteWebRoute, RemoteRefusal>) -> Void) { done(webRoute(via: via)) }
}

/// Кадры браузера в пути к телефону по одному каналу. Ретранслятор держит на телефон 64 кадра и на следующем закрывает
/// весь канал, вместе с вкладками и разрешениями (relay.py Client), а окно у каждого потока страницы свое. Поэтому у
/// канала есть и общий предел, вместе с пробными кадрами меньше мегабайта. Кадры идут строго по порядку: телефон
/// подтвердил один, значит, получил и все прежние, даже если их поток закрыт или страница его не читает (видео на паузе).
struct RemoteWebLine {
    /// Остальное в очереди ретранслятора для экрана, вкладок и ответов.
    static let maxFrames = 32
    /// Сверх предела потоки, у которых в пути ничего нет, шлют по кадру. Иначе несколько видео на паузе заняли бы весь
    /// канал: их кадры дошли, но подтвердить их некому, пока не подтвердят что-нибудь после них.
    static let probes = 6

    /// Номер последнего отправленного кадра и последнего, который телефон точно получил.
    private(set) var last = 0
    private var got = 0

    var isOpen: Bool { last - got < Self.maxFrames }
    var canProbe: Bool { last - got < Self.maxFrames + Self.probes }

    /// Кадр n телефон, может быть, еще не получил.
    func awaits(_ n: Int) -> Bool { n > got }

    /// Отправляем кадр, возвращает его номер.
    mutating func send() -> Int {
        last += 1
        return last
    }

    mutating func received(through n: Int) { got = max(got, n) }
}

@MainActor
final class RemoteWeb: RemoteWebSource {
    static let shared = RemoteWeb()
    /// Настройка «Браузер с телефона», по умолчанию выключена.
    static let enabledKey = "remoteBrowser"

    /// mihomo держат сессии через proxy, а без них браузер телефона или другого Mac. Маршрут отпускается, когда потоков
    /// по нему нет пять минут: страницу читают, и соединения закрыты.
    private final class Hold {
        var ticket: ProxyHold.Ticket?
        var ready = false
        var used = Date()
        var waiting: [(String?) -> Void] = []
        let streams = NSHashTable<WebConnection>.weakObjects()
    }
    private var holds: [BrowserRoute: Hold] = [:]
    /// Когда держатель не взялся: соединений у страницы десятки, и каждое не должно запускать его снова.
    private var failed: [BrowserRoute: Date] = [:]
    static let idle: TimeInterval = 300
    /// Запрос телефона живет 15 секунд. Не успели: пусть спросит снова, mihomo тем временем поднимается.
    static let patience: TimeInterval = 12

    func webRoute(via: String?, done: @escaping @MainActor (Result<RemoteWebRoute, RemoteRefusal>) -> Void) {
        let found = webRoute(via: via)
        guard case .success(let now) = found else { return done(found) }
        let route = route(via)
        if let hold = holds[route], hold.ready {
            hold.used = Date()
            return done(found)
        }
        // mihomo уже держит сессия: отвечаем сразу, а держатель берем на случай, если она закроется
        if ProxyBrowser.listening(now.port) {
            if failed[route].map({ Date().timeIntervalSince($0) > 60 }) ?? true { keep(route) { _ in } }
            return done(found)
        }
        var answered = false
        func answer(_ result: Result<RemoteWebRoute, RemoteRefusal>) {
            guard !answered else { return }
            answered = true
            done(result)
        }
        // пояс и страна известны только после запуска, поэтому маршрут берем заново
        keep(route) { [weak self] problem in answer(problem != nil ? .failure(.proxyDown) : self?.webRoute(via: via) ?? .failure(.proxyDown)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.patience) { MainActor.assumeIsolated { answer(.failure(.proxyStarting)) } }
    }

    private func keep(_ route: BrowserRoute, _ done: @escaping (String?) -> Void) {
        if let hold = holds[route] {
            hold.used = Date()
            if hold.ready { done(nil) } else { hold.waiting.append(done) }
            return
        }
        let hold = Hold()
        hold.waiting = [done]
        holds[route] = hold
        func lost(_ problem: String?) {
            if problem != nil, holds[route] === hold { holds[route] = nil }
            hold.ready = problem == nil
            failed[route] = problem == nil ? nil : Date()
            hold.used = Date()
            let waiting = hold.waiting
            hold.waiting = []
            waiting.forEach { $0(problem) }
        }
        hold.ticket = ProxyHold.shared.acquire(via: route.via, done: { lost($0) }, lost: { lost($0) })
        watch(route, hold)
    }

    private func watch(_ route: BrowserRoute, _ hold: Hold) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self, weak hold] in
            MainActor.assumeIsolated {
                guard let self, let hold, self.holds[route] === hold else { return }
                if !hold.streams.allObjects.isEmpty { hold.used = Date() }
                guard hold.ready, Date().timeIntervalSince(hold.used) >= Self.idle else { return self.watch(route, hold) }
                self.holds[route] = nil
                ProxyHold.shared.release(hold.ticket)
            }
        }
    }

    /// Состояние proxy после запуска mihomo свежее у ProxyBrowser: держатель перечитывает его сам.
    private var proxy: AppState.Proxy? { ProxyBrowser.shared.proxy ?? Backend.main?.state.proxy }

    private func route(_ via: String?) -> BrowserRoute {
        // Подписку телефон берет из вкладки или из выбора в листе «Новая»; "" каскад. Без via маршрут браузера по
        // умолчанию, а неизвестная подписка идет каскадом, как у proxy browser
        let name = via ?? Backend.main?.state.defaultSubscription(.browser)
        return name.flatMap { n in proxy?.subscriptions?.contains { $0.name == n } == true ? .subscription(n) : nil } ?? .cascade
    }

    func webRoute(via: String?) -> Result<RemoteWebRoute, RemoteRefusal> {
        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return .failure(.webOff) }
        guard proxy?.configured == true else { return .failure(.noProxy) }
        let route = route(via)
        guard let port = route.port(proxy) else { return .failure(.noProxy) }
        let identity = BrowserIdentity.of(route, proxy)
        return .success(RemoteWebRoute(port: port, zone: identity.zone, language: identity.language, exit: route.exit(proxy)))
    }

    func connect(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) -> RemoteWebStream {
        let stream = WebConnection(port: port, onData: onData, onClose: onClose)
        holds.first { $0.key.port(proxy) == port }?.value.streams.add(stream)
        return stream
    }
}

/// Соединение с портом mihomo на 127.0.0.1. Читает кусками до 24 КБ: в base64 с JSON кусок помещается в одно
/// сообщение Noise (до 64 КБ).
@MainActor
private final class WebConnection: RemoteWebStream {
    private let connection: NWConnection
    private let onData: (Data) -> Void
    private var onClose: (() -> Void)?
    private var paused = false
    /// Чтение остановилось из-за паузы: после нее начать снова.
    private var idle = false

    init(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(integerLiteral: UInt16(clamping: port)), using: .tcp)
        self.onData = onData
        self.onClose = onClose
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: Task { @MainActor in self?.finish() }
            default: break
            }
        }
        connection.start(queue: .main)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 24 * 1024) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self else { return }
                if let data, !data.isEmpty { self.onData(data) }
                if done || error != nil { self.finish() } else if self.paused { self.idle = true } else { self.receive() }
            }
        }
    }

    func pause(_ on: Bool) {
        paused = on
        guard !on, idle, onClose != nil else { return }
        idle = false
        receive()
    }

    func send(_ data: Data, sent: @escaping @MainActor () -> Void) {
        connection.send(content: data, completion: .contentProcessed { error in
            if error == nil { Task { @MainActor in sent() } }
        })
    }

    func close() {
        onClose = nil
        connection.cancel()
    }

    private func finish() {
        guard let done = onClose else { return }
        onClose = nil
        connection.cancel()
        done()
    }
}
