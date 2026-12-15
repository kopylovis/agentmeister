import Foundation

// Клиентская сторона удаленного доступа: этот Mac управляет другим через тот же ретранслятор и протокол, что и
// телефон (remote/PROTOCOL.md). Здесь код сопряжения и канал до ретранслятора.

/// Что пошло не так в разговоре с другим Mac.
enum RemoteMacError: Error, Equatable {
    /// Соединение закрылось. Код закрытия WebSocket, 0 если его не было (пропала сеть, закрыли сами).
    case closed(Int)
    case timeout
    /// Собеседник нарушил протокол.
    case broken(String)
    /// Mac ответил отказом: код из RemoteRefusal или unsupported.
    case refused(String)
    /// Сообщение не влезает в одно сообщение Noise.
    case tooLong
    /// Ключ заперт: Touch ID или пароль не прошли или их отменили.
    case locked
    /// Ключ не открывается на этом Mac: нужно сопрячь заново.
    case keyLost

    /// Неизвестный ящик, Mac не в сети или доступ отозван: ретранслятор их не различает (PROTOCOL.md, раздел 7).
    static let noAccess = 4404
}

/// Адреса ретранслятора: только https без пути и строки запроса, ящик 22–64 символа.
enum RelayAddress {
    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: "\\A" + pattern + "\\z", options: .regularExpression) != nil
    }

    static func validRelay(_ url: String) -> Bool { matches(url, #"https://[a-z0-9.-]+(:[0-9]{1,5})?"#) }
    static func validMailbox(_ id: String) -> Bool { matches(id, "[A-Za-z0-9_-]{22,64}") }
    /// Токен ретранслятора: base64url 32 байт.
    static func validToken(_ token: String) -> Bool { matches(token, "[A-Za-z0-9_-]{43}") }

    static func clientURL(_ relay: String, _ mailbox: String) -> URL? {
        guard validRelay(relay), validMailbox(mailbox) else { return nil }
        return URL(string: "wss://" + relay.dropFirst("https://".count) + "/v1/mailbox/" + mailbox + "/client")
    }
}

/// Код сопряжения с другого Mac (PROTOCOL.md, раздел 3): `amr1:` и base64url от JSON. Вставляют его текстом, сам
/// код или ссылку, которую показывает QR.
struct RemotePairingCode: Equatable, CustomStringConvertible {
    enum Problem: Error, Equatable { case notACode, malformed, unsupportedVersion, expired }

    var relay: String
    var mailbox: String
    var macKey: Data
    var psk: Data
    var token: String
    var expires: Date

    /// Без секрета и токена: строка может попасть в журнал.
    var description: String { "RemotePairingCode(\(relay), до \(Int(expires.timeIntervalSince1970)))" }

    static func parse(_ input: String, now: Date = Date()) throws -> RemotePairingCode {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let code: Substring
        if text.hasPrefix("amr1:") {
            code = text[...]
        } else if text.hasPrefix("https://"), let hash = text.firstIndex(of: "#") {
            code = text[text.index(after: hash)...]
        } else {
            throw Problem.notACode
        }
        guard code.hasPrefix("amr1:") else { throw Problem.notACode }
        guard let raw = Data(b64u: String(code.dropFirst("amr1:".count))),
              let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let version = o["v"] as? Int else { throw Problem.malformed }
        guard version == 1 else { throw Problem.unsupportedVersion }
        guard let relay = o["r"] as? String, RelayAddress.validRelay(relay),
              let mailbox = o["m"] as? String, RelayAddress.validMailbox(mailbox),
              let key = (o["k"] as? String).flatMap({ Data(b64u: $0) }), (try? NoiseP256.peer(key)) != nil,
              let psk = (o["p"] as? String).flatMap({ Data(b64u: $0) }), psk.count == 32,
              let token = o["t"] as? String, RelayAddress.validToken(token),
              let expires = (o["x"] as? NSNumber)?.doubleValue else { throw Problem.malformed }
        guard now.timeIntervalSince1970 < expires else { throw Problem.expired }
        return RemotePairingCode(relay: relay, mailbox: mailbox, macKey: key, psk: psk, token: token,
                                 expires: Date(timeIntervalSince1970: expires))
    }
}

enum RelayMessage: Equatable {
    case text(String)
    case data(Data)
}

/// Соединение WebSocket. send только ставит сообщение в очередь, порядок сохраняется: шифры считают nonce по
/// порядку отправки. Ошибка отправки видна как ошибка receive. В тестах вместо сети подделка.
@MainActor
protocol RelaySocket: AnyObject {
    func send(_ message: RelayMessage)
    /// Следующее сообщение. Закрытое соединение дает RemoteMacError.closed.
    func receive() async throws -> RelayMessage
    func close()
}

typealias RelayDialer = @MainActor (URL) -> RelaySocket

@MainActor
final class URLRelaySocket: RelaySocket {
    private static let session = URLSession(configuration: .ephemeral)
    private let task: URLSessionWebSocketTask

    init(_ url: URL) {
        task = Self.session.webSocketTask(with: url)
        task.resume()
    }

    func send(_ message: RelayMessage) {
        switch message {
        case .text(let s): task.send(.string(s)) { _ in }
        case .data(let d): task.send(.data(d)) { _ in }
        }
    }

    func receive() async throws -> RelayMessage {
        let task = self.task
        return try await withCheckedThrowingContinuation { done in
            task.receive { result in
                switch result {
                case .success(.string(let s)): done.resume(returning: .text(s))
                case .success(.data(let d)): done.resume(returning: .data(d))
                case .success: done.resume(throwing: RemoteMacError.broken("unknown frame"))
                case .failure: done.resume(throwing: RemoteMacError.closed(task.closeCode.rawValue))
                }
            }
        }
    }

    func close() { task.cancel(with: .normalClosure, reason: nil) }
}

/// Канал до другого Mac через ретранслятор: одно сообщение Noise на двоичный кадр (PROTOCOL.md, раздел 7).
@MainActor
final class RelayChannel {
    private final class Flag { var on = false }
    private let socket: RelaySocket

    private init(_ socket: RelaySocket) { self.socket = socket }

    /// Войти в ящик по токену. Нет доступа, RemoteMacError.closed(4404).
    static func open(_ dial: RelayDialer, relay: String, mailbox: String, token: String,
                     timeout: TimeInterval = 15) async throws -> RelayChannel {
        guard let url = RelayAddress.clientURL(relay, mailbox) else { throw RemoteMacError.broken("bad relay address") }
        let channel = RelayChannel(dial(url))
        do {
            let hello = try JSONSerialization.data(withJSONObject: ["token": token])
            channel.socket.send(.text(String(decoding: hello, as: UTF8.self)))
            guard try await channel.next(timeout) == .text("ready") else { throw RemoteMacError.broken("no ready") }
            return channel
        } catch {
            channel.close()
            throw error
        }
    }

    func send(_ message: Data) { socket.send(.data(message)) }

    /// Следующее сообщение Noise. Таймаут и отмена задачи закрывают канал: продолжать его после них нельзя.
    func receive(timeout: TimeInterval? = nil) async throws -> Data {
        guard case .data(let d) = try await next(timeout), d.count <= NoiseCrypto.maxMessage else {
            close()
            throw RemoteMacError.broken("unexpected frame")
        }
        return d
    }

    private func next(_ timeout: TimeInterval?) async throws -> RelayMessage {
        let socket = self.socket, late = Flag()
        let alarm = timeout.map { seconds in
            Task { @MainActor in
                try await Task.sleep(for: .seconds(seconds))
                late.on = true
                socket.close()
            }
        }
        defer { alarm?.cancel() }
        do {
            return try await withTaskCancellationHandler {
                try await socket.receive()
            } onCancel: {
                Task { @MainActor in socket.close() }
            }
        } catch {
            if late.on { throw RemoteMacError.timeout }
            try Task.checkCancellation()
            throw error
        }
    }

    func close() { socket.close() }
}
