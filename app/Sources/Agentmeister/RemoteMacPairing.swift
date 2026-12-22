import Foundation

/// Сопряжение с другим Mac со стороны того, кто будет управлять (PROTOCOL.md, раздел 4): вставить код с того Mac,
/// показать шесть цифр, дождаться, пока их впишут там.
@MainActor
final class RemoteMacPairing: ObservableObject {
    enum Step: Equatable {
        case idle
        case connecting
        /// Эти шесть цифр вводят на другом Mac.
        case confirm(sas: String, expires: Date)
        case paired(RemoteMac)
        case failed(Failure)
    }

    enum Failure: Equatable {
        case badCode(RemotePairingCode.Problem)
        /// Вставили код этого же Mac.
        case thisMac
        /// Окно с QR на том Mac закрыли, код уже использован или тот Mac не в сети: ретранслятор их не различает.
        case codeRejected
        /// Рукопожатие не сошлось: код не от этого Mac, подменен или часы двух Mac расходятся больше чем на две минуты.
        case handshake
        /// К тому Mac уже подключено столько устройств, сколько пускает ретранслятор.
        case busy
        /// На том Mac нажали «Отклонить», трижды ошиблись в коде или вышло время.
        case macClosed
        case timeout, network
        /// Touch ID или пароль отменили.
        case locked
        /// Сопряжение прошло, но запись не сохранилась: на том Mac этот нужно отозвать.
        case storage
    }

    static let defaultName = "Mac"

    @Published private(set) var step = Step.idle
    private let keys: RemoteMacKeys
    private let dial: RelayDialer
    private let save: (RemoteMac) throws -> Void
    /// Ящик этого Mac, чтобы не сопрячь его с самим собой.
    private let ownMailbox: () -> String?
    private let device: String
    private let now: () -> Date
    private let timeout: TimeInterval
    private var job: Task<Void, Never>?
    private var generation = 0

    init(keys: RemoteMacKeys, dial: @escaping RelayDialer = { URLRelaySocket($0) },
         save: @escaping (RemoteMac) throws -> Void = { try RemoteMacStore().put($0) },
         ownMailbox: @escaping () -> String? = { RemoteStore.relay()?.mailbox },
         device: String = RemoteHost.macName, now: @escaping () -> Date = Date.init, timeout: TimeInterval = 15) {
        self.keys = keys
        self.dial = dial
        self.save = save
        self.ownMailbox = ownMailbox
        self.device = String(device.prefix(40))
        self.now = now
        self.timeout = timeout
    }

    func start(_ input: String) {
        cancel()
        let gen = generation
        step = .connecting
        job = Task { [weak self] in
            guard let self else { return }
            let end: Step
            do {
                end = .paired(try await self.pair(RemotePairingCode.parse(input, now: self.now()), gen))
            } catch {
                end = .failed(self.failure(error))
            }
            // отмененное сопряжение новому шаг не портит
            if gen == self.generation { self.step = end }
        }
    }

    func cancel() {
        generation += 1
        job?.cancel()
        job = nil
        step = .idle
    }

    private struct Stop: Error { let failure: Failure }

    private func pair(_ code: RemotePairingCode, _ gen: Int) async throws -> RemoteMac {
        guard code.mailbox != ownMailbox() else { throw Stop(failure: .thisMac) }
        try await keys.unlock()
        let mine = try keys.create()
        let hs = try NoiseHandshake(pattern: .ikpsk1, initiator: true, mailbox: code.mailbox, s: mine.key,
                                    remoteStatic: code.macKey, psk: code.psk)
        let msg1 = try await RemoteMacHandshake.write(hs, ["ts": Int(now().timeIntervalSince1970), "device": device])
        let channel = try await RelayChannel.open(dial, relay: code.relay, mailbox: code.mailbox, token: code.token, timeout: timeout)
        defer { channel.close() }
        channel.send(msg1)
        try await RemoteMacHandshake.read(hs, channel.receive(timeout: timeout))
        let ciphers = try hs.split()
        let hello: [String: Any] = ["t": "hello", "kind": "mac", "app": RemoteStore.App.current.json]
        channel.send(try NoiseCrypto.seal(ciphers.send, JSONSerialization.data(withJSONObject: hello)))
        try Task.checkCancellation()
        if gen == generation { step = .confirm(sas: NoiseCrypto.sas(try hs.handshakeHash), expires: code.expires) }

        // тот Mac сам закроет канал, когда выйдет срок; запас на случай, если он пропал молча
        let deadline = code.expires.addingTimeInterval(10)
        while true {
            let data = try await channel.receive(timeout: max(0.1, deadline.timeIntervalSince(now())))
            guard let o = try JSONSerialization.jsonObject(with: NoiseCrypto.open(ciphers.recv, data)) as? [String: Any] else {
                throw RemoteMacError.broken("not json")
            }
            guard o["t"] as? String == "paired" else { continue }
            let relay = o["relay"] as? String ?? code.relay, mailbox = o["mailbox"] as? String ?? code.mailbox
            guard let token = o["token"] as? String, RelayAddress.validToken(token), let id = o["id"] as? String,
                  RelayAddress.validRelay(relay), RelayAddress.validMailbox(mailbox) else { throw RemoteMacError.broken("bad paired") }
            let mac = RemoteMac(name: RemoteMacHello.clean(o["name"] as? String) ?? Self.defaultName, relay: relay, mailbox: mailbox,
                                macKey: code.macKey.b64u, token: token, phoneId: id, pairedAt: now().timeIntervalSince1970,
                                key: mine.stored)
            do { try save(mac) } catch { throw Stop(failure: .storage) }
            return mac
        }
    }

    private func failure(_ error: Error) -> Failure {
        var waiting = false
        if case .confirm = step { waiting = true }
        switch error {
        case let e as Stop: return e.failure
        case let e as RemotePairingCode.Problem: return .badCode(e)
        case is NoiseError: return .handshake
        case RemoteMacError.locked, RemoteMacError.keyLost: return .locked
        case RemoteMacError.timeout: return .timeout
        // 4404 до кода: нет доступа. 4429: мест нет. 1000: тот Mac сам закрыл канал. Остальное: пропала сеть
        case RemoteMacError.closed(4404): return waiting ? .macClosed : .codeRejected
        case RemoteMacError.closed(4429): return .busy
        case RemoteMacError.closed(1000): return waiting ? .macClosed : .handshake
        case RemoteMacError.broken: return .handshake
        default: return .network
        }
    }
}
