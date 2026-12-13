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
    func send(_ data: Data)
    func close()
}

/// Откуда мост берет маршрут браузера и как подключается к mihomo. В приложении RemoteWeb, в тестах подделка.
@MainActor
protocol RemoteWebSource: AnyObject {
    func webRoute(via: String?) -> Result<RemoteWebRoute, RemoteRefusal>
    func connect(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) -> RemoteWebStream
}

@MainActor
final class RemoteWeb: RemoteWebSource {
    static let shared = RemoteWeb()
    /// Настройка «Браузер с телефона», по умолчанию выключена.
    static let enabledKey = "remoteBrowser"

    func webRoute(via: String?) -> Result<RemoteWebRoute, RemoteRefusal> {
        guard UserDefaults.standard.bool(forKey: Self.enabledKey) else { return .failure(.webOff) }
        let proxy = Backend.main?.state.proxy
        guard proxy?.configured == true else { return .failure(.noProxy) }
        // Подписку телефон берет из вкладки или из выбора в листе «Новая»; "" каскад. Без via маршрут браузера по
        // умолчанию, а неизвестная подписка идет каскадом, как у proxy browser
        let name = via ?? Backend.main?.state.defaultSubscription(.browser)
        let route: BrowserRoute = name.flatMap { n in proxy?.subscriptions?.contains { $0.name == n } == true ? .subscription(n) : nil } ?? .cascade
        guard let port = route.port(proxy) else { return .failure(.noProxy) }
        let identity = BrowserIdentity.of(route, proxy)
        return .success(RemoteWebRoute(port: port, zone: identity.zone, language: identity.language, exit: route.exit(proxy)))
    }

    func connect(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) -> RemoteWebStream {
        WebConnection(port: port, onData: onData, onClose: onClose)
    }
}

/// Соединение с портом mihomo на 127.0.0.1. Читает кусками до 24 КБ: в base64 с JSON кусок помещается в одно
/// сообщение Noise (до 64 КБ).
@MainActor
private final class WebConnection: RemoteWebStream {
    private let connection: NWConnection
    private let onData: (Data) -> Void
    private var onClose: (() -> Void)?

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
                if done || error != nil { self.finish() } else { self.receive() }
            }
        }
    }

    func send(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { _ in })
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
