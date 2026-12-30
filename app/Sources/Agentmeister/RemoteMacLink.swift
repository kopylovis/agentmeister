import Foundation

/// Что другой Mac сказал о себе в `hello`.
struct RemoteMacHello: Equatable {
    var name: String?
    var canTranslate = false
    var canRestart = false
    var canQueueEdit = false
    /// Тот Mac говорит, какая у вкладки модель, и меняет ее.
    var canModels = false
    /// Тот Mac принимает отметку о прочитанных заметках.
    var canReadNotes = false
    /// Тот Mac останавливает подзадачи по просьбе отсюда.
    var canStopSubtasks = false
    /// Тот Mac умеет продолжать завершенную вкладку (tab-resume).
    var canResumeTab = false
    /// Экран проекта с диффом.
    var canReview = false
    /// Параллельные задачи.
    var canParallel = false
    /// Поиск по перепискам.
    var canSearch = false
    /// Тот Mac сам говорит, что экран вкладки изменился.
    var canWatch = false
    /// Тот Mac умеет слать уведомления другому Mac.
    var canAlert = false
    /// Режимы и обновление того Mac (status).
    var canStatus = false
    /// Новую сессию там можно открыть напрямую, мимо proxy.
    var canDirect = false
    /// Убирает этот Mac из своего списка по его просьбе.
    var canUnpair = false
    /// Файлы к первому запросу принимает до того, как вкладка открыта.
    var canNewFiles = false
    /// Переносит контекст Codex в новый Claude Code.
    var canMoveToClaude = false
    /// Повтор просьбы открыть вкладку с тем же req тот Mac узнает и второй раз ее не открывает.
    var canRepeatOpen = false
    /// Повтор «Править» с тем же req получает прежний текст.
    var canRepeatQueue = false
    /// Что тот Mac разрешил этому.
    var access = RemoteAccess.all
    /// Открывать и закрывать вкладки, менять режимы, ходить через его proxy. Без этого он на все такое ответит отказом.
    var canManage: Bool { access == .all }
    /// Клавиши, которые тот Mac понимает сверх первых версий.
    var keys: Set<String> = []
    /// Его часы в момент ответа.
    var at: Double?
    /// Агенты, которые стоят на том Mac: claude, codex, agy, ori.
    var agents: [String] = []
    var oriModel: String?

    init(_ o: [String: Any] = [:]) {
        name = Self.clean(o["name"] as? String)
        canTranslate = o["translate"] as? Bool ?? false
        access = RemoteAccess(stored: o["access"] as? String)
        canRestart = o["restart"] as? Bool ?? false
        canQueueEdit = o["queueEdit"] as? Bool ?? false
        canModels = o["models"] as? Bool ?? false
        canReadNotes = o["notesRead"] as? Bool ?? false
        canStopSubtasks = o["subtaskStop"] as? Bool ?? false
        canResumeTab = o["tabResume"] as? Bool ?? false
        canReview = o["changes"] as? Bool ?? false
        canParallel = o["parallel"] as? Bool ?? false
        canSearch = o["search"] as? Bool ?? false
        canWatch = o["screenEvents"] as? Bool ?? false
        canAlert = o["alerts"] as? Bool ?? false
        canUnpair = o["unpair"] as? Bool ?? false
        canStatus = o["status"] as? Bool ?? false
        canDirect = o["direct"] as? Bool ?? false
        canNewFiles = o["newFiles"] as? Bool ?? false
        canMoveToClaude = o["moveToClaude"] as? Bool ?? false
        canRepeatOpen = o["openReq"] as? Bool ?? false
        canRepeatQueue = o["queueReq"] as? Bool ?? false
        keys = Set((o["keys"] as? [Any] ?? []).prefix(32).compactMap { $0 as? String })
        at = (o["at"] as? NSNumber)?.doubleValue
        agents = (o["agents"] as? [Any] ?? []).compactMap { $0 as? String }.filter { $0.count <= 16 }
        oriModel = (o["oriModel"] as? String).flatMap { $0.isEmpty || $0.count > 200 ? nil : $0 }
    }

    /// Имя Mac с его слов: без управляющих символов, до 64 знаков. nil, если пустое.
    static func clean(_ name: String?) -> String? {
        guard let name else { return nil }
        let kept = String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        return kept.isEmpty ? nil : String(kept.prefix(64))
    }
}

/// Рукопожатие вне главного потока: ключ в Secure Enclave может показать окно Touch ID и ждать ответа.
enum RemoteMacHandshake {
    private struct Box<T>: @unchecked Sendable { let value: T }

    private static func offMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        let box = Box(value: work)
        do {
            return try await Task.detached(priority: .userInitiated) { Box(value: try box.value()) }.value.value
        } catch let e as NoiseError {
            throw e
        } catch {
            // не Noise, значит не сработал ключ: проверку отменили или она устарела
            throw RemoteMacError.locked
        }
    }

    static func write(_ hs: NoiseHandshake, _ payload: [String: Any]) async throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try await offMain { try hs.write(data) }
    }

    static func read(_ hs: NoiseHandshake, _ message: Data) async throws {
        _ = try await offMain { try hs.read(message) }
    }
}

/// Сообщение, разобранное не на главном потоке. Меняет его только тот, кто разбирал.
struct RemoteMacMessage: @unchecked Sendable { let fields: [String: Any] }

/// Расшифровка и разбор того, что пришло от другого Mac. Страница в браузере через него это мегабайты в секунду, на
/// главном потоке они тормозили все окно.
actor RemoteMacReader {
    private let cipher: NoiseCipher

    init(_ cipher: NoiseCipher) { self.cipher = cipher }

    /// Байты страницы (`web-data`) отдаются уже как Data.
    func read(_ frame: Data) throws -> RemoteMacMessage {
        let plain = try NoiseCrypto.open(cipher, frame)
        guard var fields = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else { throw RemoteMacError.broken("not json") }
        if fields["t"] as? String == "web-data" { fields["data"] = (fields["data"] as? String).flatMap { Data(base64Encoded: $0) } }
        return RemoteMacMessage(fields: fields)
    }
}

/// Живой зашифрованный канал до другого Mac. Запросы несут `id`, ответ приходит с тем же `id`, сообщения без него это
/// события. Все на главном потоке: шифрование и отправка идут подряд, и порядок кадров совпадает с порядком nonce.
@MainActor
final class RemoteMacLink {
    nonisolated static let requestTimeout: TimeInterval = 15

    private let channel: RelayChannel
    private let sendCipher: NoiseCipher
    private let reader: RemoteMacReader
    /// Каждое сообщение Mac в порядке прихода, и ответы, и события, до того как ответ получит тот, кто спрашивал.
    /// Состояние обновляется здесь, иначе ответ со старым списком вкладок лег бы поверх более нового события.
    private let onMessage: ([String: Any]) -> Void
    private var lastId = 0
    private var pending: [Int: Reply] = [:]
    private var waiters: [CheckedContinuation<Error, Never>] = []
    private(set) var closed: Error?
    private(set) var hello = RemoteMacHello()
    /// Когда от Mac последний раз что-то пришло.
    private(set) var lastHeard = Date()
    let openedAt = Date()

    /// Ответ на отправленный запрос: он может прийти и раньше, чем его начнут ждать.
    @MainActor
    final class Reply {
        fileprivate let id: Int
        fileprivate var result: Result<[String: Any], Error>?
        fileprivate var waiter: CheckedContinuation<[String: Any], Error>?
        fileprivate var alarm: Task<Void, Error>?

        fileprivate init(_ id: Int) { self.id = id }
    }

    private init(_ channel: RelayChannel, send: NoiseCipher, recv: NoiseCipher, onMessage: @escaping ([String: Any]) -> Void) {
        self.channel = channel
        sendCipher = send
        reader = RemoteMacReader(recv)
        self.onMessage = onMessage
    }

    /// Обычный сеанс (PROTOCOL.md, раздел 5): IK с сохраненным ключом Mac. Первое сообщение собирается до
    /// подключения: если ключ заперт, сеть не трогаем.
    static func connect(_ mac: RemoteMac, key: NoiseKey, dial: RelayDialer, now: () -> Date = Date.init,
                        timeout: TimeInterval = requestTimeout, hello fields: [String: Any] = [:],
                        onStep: (RemoteMacSession.Step) -> Void = { _ in },
                        onMessage: @escaping ([String: Any]) -> Void = { _ in }) async throws -> RemoteMacLink {
        let hs = try NoiseHandshake(pattern: .ik, initiator: true, mailbox: mac.mailbox, s: key, remoteStatic: Data(b64u: mac.macKey))
        let msg1 = try await RemoteMacHandshake.write(hs, ["ts": Int(now().timeIntervalSince1970)])
        onStep(.relay)
        let channel = try await RelayChannel.open(dial, relay: mac.relay, mailbox: mac.mailbox, token: mac.token, timeout: timeout)
        onStep(.mac)
        do {
            channel.send(msg1)
            try await RemoteMacHandshake.read(hs, channel.receive(timeout: timeout))
            let ciphers = try hs.split()
            let link = RemoteMacLink(channel, send: ciphers.send, recv: ciphers.recv, onMessage: onMessage)
            Task { await link.readLoop() }
            // сеанс живой только после первого сообщения этой стороны, до него тот Mac ничего не шлет
            let reply = try await link.request("hello", fields.merging(["kind": "mac", "app": RemoteStore.App.current.json]) { $1 }, timeout: timeout)
            guard reply["t"] as? String == "hello" else { throw RemoteMacError.broken("unexpected hello") }
            link.hello = RemoteMacHello(reply)
            return link
        } catch {
            channel.close()
            // ретранслятор впустил, значит, сеть есть и молчит именно тот Mac
            if error as? RemoteMacError == .timeout { throw RemoteMacError.closed(RemoteMacError.noAccess) }
            throw error
        }
    }

    /// Запрос и ответ на него. Отказ Mac дает RemoteMacError.refused. Таймаут канал не закрывает: ответ мог
    /// задержаться, и опоздавший просто пропускается.
    @discardableResult
    func request(_ type: String, _ fields: [String: Any] = [:], timeout: TimeInterval = requestTimeout) async throws -> [String: Any] {
        try await answer(begin(type, fields, timeout: timeout))
    }

    /// Отправить запрос и не ждать: несколько подряд уходят в том порядке, в котором их начали.
    func begin(_ type: String, _ fields: [String: Any], timeout: TimeInterval = requestTimeout) throws -> Reply {
        if let closed { throw closed }
        lastId += 1
        let id = lastId
        var message = fields
        message["t"] = type
        message["id"] = id
        let plain = try JSONSerialization.data(withJSONObject: message)
        guard plain.count <= NoiseCrypto.maxPlaintext else { throw RemoteMacError.tooLong }
        let reply = Reply(id)
        reply.alarm = Task { @MainActor [weak self] in
            try await Task.sleep(for: .seconds(timeout))
            self?.finish(id, .failure(RemoteMacError.timeout))
        }
        pending[id] = reply
        do {
            channel.send(try NoiseCrypto.seal(sendCipher, plain))
        } catch {
            shut(error)
        }
        return reply
    }

    func answer(_ reply: Reply) async throws -> [String: Any] {
        let id = reply.id
        let message: [String: Any] = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { done in
                if let result = reply.result { done.resume(with: result) } else { reply.waiter = done }
            }
        } onCancel: {
            Task { @MainActor in self.finish(id, .failure(CancellationError())) }
        }
        if message["t"] as? String == "error" { throw RemoteMacError.refused(message["error"] as? String ?? "unknown") }
        return message
    }

    /// Сообщение без ответа (`web-data`, `web-close`): порядок держит канал.
    func post(_ type: String, _ fields: [String: Any]) {
        guard closed == nil else { return }
        var message = fields
        message["t"] = type
        guard let plain = try? JSONSerialization.data(withJSONObject: message), plain.count <= NoiseCrypto.maxPlaintext else { return }
        do { channel.send(try NoiseCrypto.seal(sendCipher, plain)) } catch { shut(error) }
    }

    private func finish(_ id: Int, _ result: Result<[String: Any], Error>) {
        guard let reply = pending.removeValue(forKey: id) else { return }
        reply.alarm?.cancel()
        reply.result = result
        reply.waiter?.resume(with: result)
        reply.waiter = nil
    }

    private func readLoop() async {
        do {
            while true {
                // следующее сообщение берем после этого: порядок кадров это порядок nonce
                let message = try await reader.read(try await channel.receive()).fields
                guard closed == nil else { return }
                lastHeard = Date()
                onMessage(message)
                if let id = message["id"] as? Int { finish(id, .success(message)) }
            }
        } catch {
            shut(error)
        }
    }

    /// Канал кончился: все, кто ждал ответа, узнают причину.
    private func shut(_ reason: Error) {
        guard closed == nil else { return }
        closed = reason
        channel.close()
        for id in Array(pending.keys) { finish(id, .failure(reason)) }
        waiters.forEach { $0.resume(returning: reason) }
        waiters = []
    }

    func close() { shut(RemoteMacError.closed(0)) }

    /// Тот Mac перестал отвечать, хотя канал открыт.
    func silent() { shut(RemoteMacError.closed(RemoteMacError.noAccess)) }

    /// Сеть сменилась: канал мог умереть молча.
    func check(timeout: TimeInterval = 5) {
        Task { do { try await request("hello", timeout: timeout) } catch { silent() } }
    }

    /// Ждет, пока канал закроется, и возвращает причину.
    func untilClosed() async -> Error {
        if let closed { return closed }
        return await withCheckedContinuation { waiters.append($0) }
    }
}
