import CryptoKit
import AppKit
import Foundation
import SwiftTerm
import Testing
@testable import Agentmeister

// Сторона Mac в почтовом ящике (RemoteHost) с подменным ретранслятором и телефоном на той же реализации Noise.

@MainActor
private final class Rig {
    let mac = SoftwareNoiseKey()
    var t = Date(timeIntervalSince1970: 1_765_500_000)
    var frames: [Data] = []
    var states: [RemotePairing] = []
    var saved: [[RemoteStore.Phone]] = []
    var host: RemoteHost!

    init(phones: [RemoteStore.Phone] = []) {
        host = RemoteHost(macKey: mac, mailbox: "mbx-test-0123456789abcdef", relayURL: "https://relay.example",
                          pageURL: "https://phone.example", phones: phones, now: { [unowned self] in self.t }) { [unowned self] in
            self.frames.append($0)
        }
        host.onPairing = { [unowned self] in self.states.append($0) }
        host.onPhonesChanged = { [unowned self] in self.saved.append($0) }
        host.ready()
        frames.removeAll()
    }

    func open(_ sid: UInt32) { host.receive(RelayFrame.sid(RelayFrame.open, sid)) }
    func data(_ sid: UInt32, _ payload: Data) { host.receive(RelayFrame.sid(RelayFrame.data, sid, payload)) }

    /// Последний кадр DATA для потока: его данные.
    func lastData(_ sid: UInt32) -> Data? {
        frames.last { $0.first == RelayFrame.data && $0.dropFirst().prefix(4) == RelayFrame.sid(0, sid).dropFirst() }
            .map { Data($0.dropFirst(5)) }
    }

    func closed(_ sid: UInt32) -> Bool { frames.contains(RelayFrame.sid(RelayFrame.close, sid)) }

    var code: [String: Any] {
        guard case .waiting(let link, _) = states.last, let range = link.range(of: "#amr1:"),
              let json = Data(b64u: String(link[range.upperBound...])),
              let obj = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else { return [:] }
        return obj
    }
}

private struct Phone {
    let key = SoftwareNoiseKey()
    var hs: NoiseHandshake?
    var send: NoiseCipher?
    var recv: NoiseCipher?

    mutating func hello(_ pattern: NoiseHandshake.Pattern, mac: Data, psk: Data? = nil, ts: Date,
                        device: String = "iPhone 17", mailbox: String = "mbx-test-0123456789abcdef") throws -> Data {
        let hs = try NoiseHandshake(pattern: pattern, initiator: true, mailbox: mailbox, s: key, remoteStatic: mac, psk: psk)
        self.hs = hs
        let payload = try JSONSerialization.data(withJSONObject: ["ts": Int(ts.timeIntervalSince1970), "device": device])
        return try hs.write(payload)
    }

    mutating func finish(_ msg2: Data) throws {
        _ = try hs!.read(msg2)
        let c = try hs!.split()
        send = c.send
        recv = c.recv
    }

    func seal(_ obj: [String: Any]) throws -> Data {
        try NoiseCrypto.seal(send!, JSONSerialization.data(withJSONObject: obj))
    }

    func open(_ data: Data) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: NoiseCrypto.open(recv!, data)) as! [String: Any]
    }
}

private func sha(_ token: String) -> String { Data(SHA256.hash(data: Data(token.utf8))).hex }

@MainActor
@Test func remotePairingWithCodeEntryGivesThePhoneAPermanentToken() throws {
    let rig = Rig()
    rig.host.startPairing()
    let code = rig.code
    #expect(code["k"] as? String == rig.mac.publicKey.b64u)
    #expect(code["m"] as? String == "mbx-test-0123456789abcdef")
    #expect(code["r"] as? String == "https://relay.example")
    let token = try #require(code["t"] as? String), psk = try #require(Data(b64u: code["p"] as! String))
    // одноразовый токен с концом срока ушел на ретранслятор
    #expect(rig.frames.contains(RelayFrame.tokenAdd(Data(SHA256.hash(data: Data(token.utf8))), once: true,
                                                     expires: UInt64(rig.t.timeIntervalSince1970 + 120))))

    var phone = Phone()
    rig.open(7)
    rig.data(7, try phone.hello(.ikpsk1, mac: rig.mac.publicKey, psk: psk, ts: rig.t, device: "iPhone 17\u{7}\u{1b}[31m"))
    try phone.finish(try #require(rig.lastData(7)))
    let sas = NoiseCrypto.sas(try phone.hs!.handshakeHash)
    // до первого сообщения телефона код не спрашиваем: только оно подтверждает его ключ
    guard case .waiting = rig.states.last else { Issue.record("asked for the code too early"); return }
    rig.data(7, try phone.seal(["t": "hello"]))
    #expect(rig.states.last == .confirm(device: "iPhone 17[31m", attemptsLeft: 3, expires: rig.t.addingTimeInterval(120)))
    // до подтверждения на Mac телефону ничего не отвечают
    let before = rig.frames.count
    rig.data(7, try phone.seal(["t": "hello"]))
    #expect(rig.frames.count == before)

    rig.host.confirm(code: "000000" == sas ? "111111" : "000000")
    #expect(rig.states.last == .confirm(device: "iPhone 17[31m", attemptsLeft: 2, expires: rig.t.addingTimeInterval(120)))
    rig.host.confirm(code: String(sas.prefix(3)) + " " + sas.suffix(3), name: "Мой телефон")
    #expect(rig.states.last == .paired(name: "Мой телефон"))
    let saved = try #require(rig.saved.last?.first)
    #expect(saved.pub == phone.key.publicKey.b64u)
    let paired = try phone.open(try #require(rig.lastData(7)))
    #expect(paired["t"] as? String == "paired")
    let permanent = try #require(paired["token"] as? String)
    #expect(sha(permanent) == saved.token_sha256)
    #expect(rig.frames.contains(RelayFrame.tokenAdd(Data(hexString: saved.token_sha256)!, once: false, expires: 0)))
    // после сопряжения канал живой
    rig.data(7, try phone.seal(["t": "hello"]))
    #expect(try phone.open(try #require(rig.lastData(7)))["t"] as? String == "hello")
    // Mac, сопряженный до этой метки, называет себя в hello
    #expect(saved.kind == nil)
    rig.data(7, try phone.seal(["t": "hello", "kind": "mac"]))
    #expect(rig.saved.last?.first?.kind == "mac")
}

/// Версия приложения из hello лежит у телефона, старое приложение, которое ее не называет, отмечено пустой записью.
@MainActor
@Test func phoneTellsItsAppVersionInHello() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: "")])
    func enter(_ sid: UInt32, _ hello: [String: Any]) throws {
        rig.open(sid)
        rig.data(sid, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
        try phone.finish(try #require(rig.lastData(sid)))
        rig.data(sid, try phone.seal(hello))
    }
    try enter(1, ["t": "hello"])
    #expect(rig.saved.last?.first?.app == RemoteStore.App())
    try enter(2, ["t": "hello", "app": ["platform": "ios", "version": "0.1.1", "build": 33]])
    #expect(rig.saved.last?.first?.app == .init(platform: "ios", version: "0.1.1", build: 33))
    // тем же hello телефон проверяет связь, версию в нем он может и не повторить; лишний раз файл не пишется
    let saves = rig.saved.count
    rig.data(2, try phone.seal(["t": "hello"]))
    rig.data(2, try phone.seal(["t": "hello", "app": ["platform": "ios", "version": "0.1.1", "build": 33]]))
    #expect(rig.saved.count == saves)
    // чужой текст в строку устройства не попадает
    rig.data(2, try phone.seal(["t": "hello", "app": ["platform": "ios", "version": "1.0\nхитрая строка"]]))
    #expect(rig.saved.last?.first?.app == RemoteStore.App())
    // вернулся на старую сборку
    try enter(3, ["t": "hello", "app": ["platform": "android", "version": "0.1.0", "build": 76]])
    try enter(4, ["t": "hello"])
    #expect(rig.saved.last?.first?.app == RemoteStore.App())
}

@MainActor
@Test func remoteSessionAcceptsOnlyPairedPhonesWithFreshUniqueHellos() throws {
    var known = Phone()
    let record = RemoteStore.Phone(id: "p1", device: "iPhone", pub: known.key.publicKey.b64u,
                                   token_sha256: sha("tok"), added: 0)
    let rig = Rig(phones: [record])

    rig.open(1)
    let msg1 = try known.hello(.ik, mac: rig.mac.publicKey, ts: rig.t.addingTimeInterval(-60))
    rig.data(1, msg1)
    try known.finish(try #require(rig.lastData(1)))
    rig.data(1, try known.seal(["t": "hello"]))
    #expect(try known.open(try #require(rig.lastData(1)))["t"] as? String == "hello")
    rig.data(1, try known.seal(["t": "nope", "id": 5]))
    let err = try known.open(try #require(rig.lastData(1)))
    #expect(err["error"] as? String == "unsupported" && err["id"] as? Int == 5)
    #expect(rig.host.liveCount == 1)

    rig.open(2)  // тот же первый пакет еще раз: повтор
    rig.data(2, msg1)
    #expect(rig.closed(2))

    var stranger = Phone()
    rig.open(3)
    rig.data(3, try stranger.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    #expect(rig.closed(3))

    var late = known
    rig.open(4)
    rig.data(4, try late.hello(.ik, mac: rig.mac.publicKey, ts: rig.t.addingTimeInterval(-300)))
    #expect(rig.closed(4))

    var wrongBox = known
    rig.open(5)
    rig.data(5, try wrongBox.hello(.ik, mac: rig.mac.publicKey, ts: rig.t, mailbox: "another-mailbox-0123456789"))
    #expect(rig.closed(5))

    // без идущего сопряжения psk-рукопожатие не принимается
    var pairing = Phone()
    rig.open(6)
    rig.data(6, try pairing.hello(.ikpsk1, mac: rig.mac.publicKey, psk: Data(count: 32), ts: rig.t))
    #expect(rig.closed(6))
}

@MainActor
@Test func remoteRevokedPhoneCannotSaveItselfBack() throws {
    var known = Phone()
    let record = RemoteStore.Phone(id: "p1", device: "iPhone", pub: known.key.publicKey.b64u, token_sha256: sha("tok"), added: 0)
    let rig = Rig(phones: [record])
    rig.open(1)
    rig.data(1, try known.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try known.finish(try #require(rig.lastData(1)))
    rig.data(1, try known.seal(["t": "push", "id": 1, "token": "abc"]))
    #expect(rig.saved.count == 1)
    // agentmeister remote forget уже переписал файл, а опрос моста еще не прошел
    rig.host.refreshPhones = { [unowned rig] in rig.host.update(phones: []) }
    rig.data(1, try known.seal(["t": "push", "id": 2, "token": "def"]))
    #expect(rig.saved.count == 1 && rig.closed(1))
    rig.open(2)
    rig.data(2, try known.hello(.ik, mac: rig.mac.publicKey, ts: rig.t.addingTimeInterval(1)))
    #expect(rig.closed(2) && rig.saved.count == 1)
}

/// Устройство убирает из списка только себя, на любом уровне доступа. Ответ уходит раньше закрытия канала.
@MainActor
@Test func remoteDeviceRemovesItselfAndNobodyElse() throws {
    var phone = Phone(), other = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok1"), access: "alerts"),
                           RemoteStore.Phone(id: "p2", pub: other.key.publicKey.b64u, token_sha256: sha("tok2"))])
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    rig.open(2)
    rig.data(2, try other.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try other.finish(try #require(rig.lastData(2)))
    rig.data(2, try other.seal(["t": "hello", "id": 1]))
    #expect(try other.open(try #require(rig.lastData(2)))["unpair"] as? Bool == true)
    rig.data(1, try phone.seal(["t": "hello", "id": 1]))
    #expect(try phone.open(try #require(rig.lastData(1)))["unpair"] as? Bool == true)

    // чужой id в запросе ничего не значит
    rig.data(1, try phone.seal(["t": "unpair", "id": 2, "phone": "p2"]))
    #expect(try phone.open(try #require(rig.lastData(1)))["t"] as? String == "ok")
    #expect(rig.saved.last?.map(\.id) == ["p2"])
    #expect(rig.frames.contains(Data([RelayFrame.tokenDel]) + Data(hexString: sha("tok1"))!))
    #expect(!rig.frames.contains(Data([RelayFrame.tokenDel]) + Data(hexString: sha("tok2"))!))
    #expect(rig.host.livePhones == ["p2"])

    // канал ждет, пока ответ прочтут, но ничего больше не делает: у телефона без записи прав нет никаких
    let frames = rig.frames.count, saved = rig.saved.count
    #expect(!rig.closed(1))
    rig.data(1, try phone.seal(["t": "hello", "id": 3]))
    rig.data(1, try phone.seal(["t": "push", "id": 4, "token": "abc"]))
    #expect(rig.frames.count == frames && rig.saved.count == saved)
    rig.host.tick()
    #expect(!rig.closed(1))
    rig.t = rig.t.addingTimeInterval(RemoteHost.leaveWait)
    rig.host.tick()
    #expect(rig.closed(1) && !rig.closed(2) && rig.saved.last?.map(\.id) == ["p2"])

    // прежним ключом больше не войти
    rig.open(3)
    rig.data(3, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    #expect(rig.closed(3))
}

@MainActor
@Test func remotePairingFailsAfterThreeWrongCodesOrTimeout() throws {
    let rig = Rig()
    rig.host.startPairing()
    let psk = Data(b64u: rig.code["p"] as! String)!
    var phone = Phone()
    rig.open(1)
    rig.data(1, try phone.hello(.ikpsk1, mac: rig.mac.publicKey, psk: psk, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    rig.data(1, try phone.seal(["t": "hello"]))
    let sas = NoiseCrypto.sas(try phone.hs!.handshakeHash)
    let wrong = sas == "123456" ? "654321" : "123456"
    for _ in 0..<3 { rig.host.confirm(code: wrong) }
    #expect(rig.states.last == .failed(.wrongCode))
    #expect(rig.closed(1))
    #expect(rig.saved.isEmpty)
    rig.host.confirm(code: sas)  // после провала верный код уже ничего не дает
    #expect(rig.saved.isEmpty)

    rig.host.startPairing()
    let token = rig.code["t"] as! String
    rig.t = rig.t.addingTimeInterval(121)
    rig.host.tick()
    #expect(rig.states.last == .failed(.timedOut))
    #expect(rig.frames.last == Data([RelayFrame.tokenDel]) + Data(SHA256.hash(data: Data(token.utf8))))
}

@MainActor
@Test func remoteRevokingAPhoneDropsItsTokenAndChannel() throws {
    var phone = Phone()
    let record = RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))
    let rig = Rig(phones: [record])
    rig.open(3)
    rig.data(3, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(3)))
    rig.data(3, try phone.seal(["t": "hello"]))
    rig.host.update(phones: [])
    #expect(rig.frames.contains(Data([RelayFrame.tokenDel]) + Data(hexString: sha("tok"))!))
    #expect(rig.closed(3))
    #expect(rig.host.liveCount == 0)
    // после переподключения к ретранслятору токены приходят заново, отозванного среди них нет
    rig.frames.removeAll()
    rig.host.ready()
    #expect(rig.frames == [Data([RelayFrame.tokensClear])])
}

@MainActor
@Test func remoteRequestWithAnInfiniteIdIsAnsweredWithoutIt() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ json: String) throws -> [String: Any] {
        rig.data(1, try NoiseCrypto.seal(try #require(phone.send), Data(json.utf8)))
        return try phone.open(try #require(rig.lastData(1)))
    }
    // ответ с бесконечностью уронил бы приложение вместе со вкладками
    for id in ["-1e400", "[-1e400]", "{\"a\":-1e400}"] {
        let answer = try ask("{\"t\":\"hello\",\"id\":\(id)}")
        #expect(answer["t"] != nil && answer["id"] == nil)
    }
    #expect(try ask(#"{"t":"hello","id":7}"#)["id"] as? Int == 7)
    #expect(try ask(#"{"t":"hello","id":"a7"}"#)["id"] as? String == "a7")
    #expect(!rig.closed(1))
}

@Test func remoteDeviceNameIsTrimmedAndCleaned() {
    let long = String(repeating: "x", count: 60)
    #expect(RemoteHost.device(Data(#"{"device":"\#(long)"}"#.utf8)).count == 40)
    #expect(RemoteHost.device(Data(#"{"device":"Pixel\u0000\u0008 9"}"#.utf8)) == "Pixel 9")
    #expect(RemoteHost.device(Data(#"{"name":"","device":"iPad"}"#.utf8)) == "iPad")
    #expect(RemoteHost.device(Data("junk".utf8)) == "")
}

@MainActor
final class FakeTabs: RemoteTabSource {
    var tabs = [
        RemoteTab(id: "a", title: "Вебхуки", project: "ledger", agent: "claude", status: "waiting", direct: false,
                  subscription: "main", exit: "KZ", strict: true, readOnly: false, working: 2,
                  ring: [.init(id: "agent-1", state: "running"), .init(id: "shell-2", state: "failed")]),
        RemoteTab(id: "t", title: "zsh", project: "infra", agent: "terminal", status: "idle", direct: true,
                  subscription: nil, exit: nil, strict: false, readOnly: true),
    ]
    var typed: [(String, String)] = []

    func remoteTabs() -> [RemoteTab] { tabs }
    /// Кто слушает вывод вкладок.
    var outputs: [String: @Sendable () -> Void] = [:]
    var screensAsked = 0
    var suggestion: String?
    /// Что стоит в поле агента на том Mac.
    var draft: String?
    func remoteOutput(_ id: String, _ handler: (@Sendable () -> Void)?) -> Bool {
        guard handler == nil || tabs.contains(where: { $0.id == id }) else { return false }
        outputs[id] = handler
        return true
    }
    func remoteScreen(_ id: String, from: Int?, to: Int?) -> RemoteScreen? {
        guard tabs.contains(where: { $0.id == id }) else { return nil }
        screensAsked += 1
        let start = from ?? 1000, count = max(0, min(4000, (to ?? start + 4000) - start))
        var s = RemoteScreen(lines: (0..<count).map { "строка \($0)" })
        s.rows = Array(start..<(start + count))
        s.oldest = 10
        s.prompts = [PromptMark(row: 1200, text: "проверь все")]
        s.suggestion = suggestion
        s.draft = draft
        s.choice = choice
        return s
    }
    var choice: RemoteChoice?
    var sentNow: [Bool] = []
    func remoteSend(_ id: String, text: String, now: Bool) -> RemoteRefusal? {
        guard let tab = tabs.first(where: { $0.id == id }) else { return .noTab }
        if tab.readOnly { return .readOnly }
        guard let clean = RemoteInput.clean(text) else { return .badText }
        typed.append((id, RemoteInput.typed(clean)))
        sentNow.append(now)
        return nil
    }
    func remoteKey(_ id: String, key: String) -> RemoteRefusal? {
        guard let tab = tabs.first(where: { $0.id == id }) else { return .noTab }
        if tab.readOnly { return .readOnly }
        guard let seq = RemoteInput.keys[key] else { return .badKey }
        typed.append((id, seq))
        return nil
    }
    var directDefault = false
    func remoteProjects() -> [RemoteProject] { [RemoteProject(id: RemoteProject.id("/Users/x/ledger"), name: "ledger")] }
    func remoteRoutes() -> RemoteRoutes? {
        RemoteRoutes(subs: [.init(name: "main", exit: "KZ"), .init(name: "work", exit: "SE")], cascadeExit: "KZ",
                     defaults: ["claude": .init(mode: "proxy", via: "work"), "codex": .init(mode: "proxy"), "agy": .init(mode: "ask"), "browser": .init(mode: "proxy")])
    }
    var openedVia: String??
    var openedRoute: RemoteRoute?
    func remoteChoiceAnswer(_ id: String, key: String) -> RemoteRefusal? { remoteKey(id, key: key) }
    var oriModel: String? = nil
    func remoteAgents() -> [String] { ["claude", "codex", "agy", "ori"] }
    func remoteOriModel() -> String? { oriModel }
    var openedModel: String?
    func remoteOpen(project: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) -> Result<String, RemoteRefusal> {
        guard project == RemoteProject.id("/Users/x/ledger") else { return .failure(.noProject) }
        guard ["claude", "codex", "agy", "ori"].contains(agent) else { return .failure(.badAgent) }
        if agent == "ori" && model == nil && oriModel == nil { return .failure(.noModel) }
        openedModel = model
        if directDefault && route == .standard { return .failure(.route) }
        let via: String? = if case .proxy(let name) = route { name } else { nil }
        openedVia = .some(via)
        openedRoute = route
        tabs.append(RemoteTab(id: "new", title: prompt ?? "", project: "ledger", agent: agent, status: "busy", direct: route == .direct,
                              subscription: via, exit: "KZ", strict: false, readOnly: false))
        return .success("new")
    }
    func remoteSessions(project: String, agent: String?) -> Result<[RemoteSession], RemoteRefusal> {
        guard project == RemoteProject.id("/Users/x/ledger") else { return .failure(.noProject) }
        let all = [RemoteSession(id: "s1", title: "тесты", agent: "claude", at: 200, branch: "main", tab: "a"),
                   RemoteSession(id: "s2", title: "ревью", agent: "codex", at: 100, elsewhere: true)]
        return .success(agent.map { a in all.filter { $0.agent == a } } ?? all)
    }
    var translateKey = true
    /// Что лежит в очереди вкладки "a": nil, очереди нет.
    var queue: String? = "fix the flaky test"
    func remoteQueueEdit(_ id: String, done: @escaping @MainActor (Result<String, RemoteRefusal>) -> Void) -> RemoteRefusal? {
        guard id == "a" else { return .noTab }
        guard let text = queue else { return .gone }
        queue = nil
        if queueSlow { queueDone = { done(.success(text)) } } else { done(.success(text)) }
        return nil
    }
    /// Забирать не сразу: текст отдаст queueDone.
    var queueSlow = false
    var queueDone: (() -> Void)?
    var queueBack: [String] = []
    func remoteQueueBack(_ id: String, text: String) { queueBack.append(id + " " + text) }
    var model = "Opus"
    var effort = "high"
    func remoteModels(_ id: String) -> Result<RemoteModelList, RemoteRefusal> {
        id == "a" ? .success(.init(items: RemoteModels.items(agent: "claude", now: RemoteModel(name: model), codex: []), efforts: RemoteModels.claudeEfforts(model)))
            : .failure(.noTab)
    }
    func remoteEffortSet(_ id: String, effort: String) -> RemoteRefusal? {
        guard id == "a" else { return .noTab }
        guard RemoteModels.claudeEfforts(model).contains(effort) else { return .noEffort }
        self.effort = effort
        return nil
    }
    func remoteModelSet(_ id: String, model: String) -> RemoteRefusal? {
        guard id == "a" else { return .noTab }
        guard let item = RemoteModels.claude.first(where: { $0.id == model }) else { return .noModel }
        self.model = item.name
        return nil
    }
    var restarts = 0
    func remoteRestart() { restarts += 1 }
    var status = RemoteStatus(modes: ["humanize": false, "guard": true], update: .init(version: "1.75.0"))
    var installs = 0
    func remoteStatus() -> RemoteStatus { status }
    var load = MacLoad(cpu: 34, ram: 84, ssd: 96, battery: 82, power: false)
    func remoteLoad() -> MacLoad { load }
    func remoteMode(_ name: String, on: Bool) async -> RemoteRefusal? {
        guard status.modes[name] != nil else { return .badRequest }
        if name == "guard" { return .failed }
        status.modes[name] = on
        return nil
    }
    func remoteUpdate(install: Bool) -> RemoteRefusal? {
        if install { installs += 1 } else { status.update?.state = .checking }
        return nil
    }
    func remoteCanTranslate() -> Bool { translateKey }
    func remoteTranslate(_ text: String, done: @escaping @MainActor (_ english: String?, _ reason: String?) -> Void) -> RemoteRefusal? {
        guard translateKey else { return .noKey }
        if text.hasPrefix("/") { done(nil, "слэш-команда") } else { done("check the tests", nil) }
        return nil
    }
    func remoteMoveToClaude(_ id: String, direct: Bool) -> Result<String, RemoteRefusal> {
        tabs.first { $0.id == id }?.direct == direct ? .success("moved") : .failure(.gone)
    }
    var resumed: [(String, RemoteRoute)] = []
    func remoteResume(project: String, agent: String, session: String, route: RemoteRoute) -> Result<String, RemoteRefusal> {
        guard project == RemoteProject.id("/Users/x/ledger") else { return .failure(.noProject) }
        switch session {
        case "s1": return .success("a")
        case "s2": return .failure(.live)
        case "s3":
            resumed.append((session, route))
            return .success("r3")
        default: return .failure(.gone)
        }
    }
    var setCalls: [(String, Bool?, Bool?)] = []
    func remoteSet(_ id: String, awake: Bool?, strict: Bool?) -> RemoteRefusal? {
        guard let tab = tabs.first(where: { $0.id == id }) else { return .noTab }
        if tab.readOnly { return .readOnly }
        setCalls.append((id, awake, strict))
        if let awake { tabs[tabs.firstIndex { $0.id == id }!].awake = awake }
        return nil
    }
    func remoteTabMove(_ id: String, near: String, after: Bool) -> RemoteRefusal? {
        guard let from = tabs.firstIndex(where: { $0.id == id }), tabs.contains(where: { $0.id == near }) else { return .noTab }
        guard id != near else { return nil }
        let tab = tabs.remove(at: from)
        tabs.insert(tab, at: tabs.firstIndex { $0.id == near }! + (after ? 1 : 0))
        return nil
    }
    var renameFails = false
    func remoteTabRename(_ id: String, title: String) async -> RemoteRefusal? {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return .noTab }
        if tabs[i].readOnly { return .readOnly }
        if renameFails { return .failed }
        tabs[i].title = title
        return nil
    }
    var tabResumes: [String] = []
    func remoteTabResume(_ id: String) -> RemoteRefusal? {
        guard let tab = tabs.first(where: { $0.id == id }) else { return .noTab }
        if tab.readOnly { return .readOnly }
        tabResumes.append(id)
        return nil
    }
    var stopCalls: [String] = []
    func remoteSubtaskStop(_ id: String, kind: String, item: String) async -> Result<Bool, RemoteRefusal> {
        guard tabs.contains(where: { $0.id == id }) else { return .failure(.noTab) }
        guard item != "9" else { return .failure(.gone) }
        stopCalls.append(kind + " " + item)
        return .success(kind == "agent")
    }
    func remoteSubtask(_ id: String, kind: String, item: String) -> Result<[String: Any], RemoteRefusal> {
        guard tabs.contains(where: { $0.id == id }) else { return .failure(.noTab) }
        switch (kind, item) {
        case ("agent", "1"):
            let agent = SubAgent(id: "1", description: "Найти вызовы", type: "Explore", file: "", modified: Date(), finished: true)
            var log = SubAgents.Transcript()
            log.prompt = "найди"
            log.calls = 3
            log.entries = [.init(id: 0, kind: .report, text: "нашел")]
            return .success(RemoteSubtasks.agentDetail(agent, transcript: log))
        case ("shell", "2"):
            let shell = BackgroundShell(id: "2", description: "lint", command: "npm run lint", output: nil, started: Date(), status: "failed", exitCode: 1, finishedAt: Date())
            return .success(RemoteSubtasks.shellDetail(shell, output: "ошибка"))
        default: return .failure(.gone)
        }
    }
    var parallel: [RemoteParallelTask] = []
    var slowParallel = false
    var finished: [String] = []
    var runs: [RemoteParallelRun] = []
    func remoteParallelNew(_ task: RemoteParallelTask) async -> Result<RemoteOpened, RemoteRefusal> {
        guard task.project == RemoteProject.id("/Users/x/ledger") else { return .failure(.noProject) }
        if task.text == "без git" { return .success(.reason("not a git repository")) }
        if slowParallel { try? await Task.sleep(for: .milliseconds(100)) }
        parallel.append(task)
        tabs.append(RemoteTab(id: "par", title: task.text, project: "ledger · par/x", agent: "claude", status: "busy", direct: false,
                              subscription: task.via, exit: "KZ", strict: false, readOnly: false, parent: task.from))
        return .success(.tab("par"))
    }
    func remoteParallelOpen(project: String, branch: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) async -> Result<RemoteOpened, RemoteRefusal> {
        branch == "par/x" ? .success(.tab("a")) : .failure(.gone)
    }
    func remoteParallelFinish(project: String, branch: String, action: String, force: Bool) -> RemoteRefusal? {
        if branch == "par/live" { return .running }
        finished.append(([action, branch] + (force ? ["force"] : [])).joined(separator: " "))
        runs = [.init(branch: branch, action: action, phase: "running", text: "Запушил")]
        return nil
    }
    func remoteParallelRuns(project: String) -> Result<[RemoteParallelRun], RemoteRefusal> { .success(runs) }
    var searched: [String] = [], cancelled: [String] = []
    /// Ответ на поиск ждет этого: так проверяется, что новый запрос снимает прошлый.
    var slowSearch = false
    func remoteSearch(_ query: String) async -> Result<RemoteSearchResults, RemoteRefusal> {
        searched.append(query)
        if slowSearch {
            try? await Task.sleep(for: .seconds(20))
            if Task.isCancelled {
                cancelled.append(query)
                return .failure(.failed)
            }
        }
        return .success(.init(items: [.init(id: "0c1d2e3f-4a5b", title: "Вебхуки", agent: "codex", folder: "ledger", project: "p", at: 5, count: 2,
                                            hits: [.init(role: "user", text: query)], tab: "a")], exact: false))
    }
    func remoteRead(_ session: String) async -> Result<RemoteTranscript, RemoteRefusal> {
        guard session == "0c1d2e3f-4a5b" else { return .failure(.gone) }
        return .success(.init(title: "Вебхуки", total: 9, messages: [.init(n: 7, role: "user", at: 5, text: "почему дважды?"), .init(n: 8, role: "codex", at: nil, text: "таймаут")]))
    }
    /// Папка git для changes и diff.
    var repo: String?
    func remoteProject(_ id: String) async -> Result<RemoteProjectInfo, RemoteRefusal> {
        guard id == RemoteProject.id("/Users/x/ledger") else { return .failure(.noProject) }
        var info = RemoteProjectInfo(id: id, name: "ledger", branch: "main", isGit: true, dirty: 2)
        info.commits = [.init(sha: "abc1234", at: 5, subject: "первый")]
        info.todos = [.init(text: "тесты", done: false)]
        info.parallel = [.init(branch: "par/x", task: "задача", ahead: 1, dirty: 0, running: true, tab: "a")]
        return .success(info)
    }
    func remoteChanges(project: String?, tab: String?) async -> Result<RemoteChanges, RemoteRefusal> {
        guard let repo, tab == "a" || project != nil else { return .failure(.noTab) }
        return await RemoteChangesReader.shared.list(repo).map { .success($0) } ?? .failure(.noGit)
    }
    func remoteDiff(project: String?, tab: String?, path: String, from: Int) async -> Result<RemoteDiff, RemoteRefusal> {
        guard let repo else { return .failure(.noTab) }
        return await RemoteChangesReader.shared.diff(repo, path: path, from: from)
    }
    var icons: [String: Data] = ["abc": Data([0x89, 0x50, 0x4e, 0x47])]
    func remoteHistory(_ id: String) -> Result<[String], RemoteRefusal> {
        guard let tab = tabs.first(where: { $0.id == id }) else { return .failure(.noTab) }
        return tab.readOnly ? .failure(.readOnly) : .success(["второй", "первый"])
    }
    func remoteIcon(_ id: String) -> Data? { icons[id] }
    func remoteCommands(_ id: String) -> Result<[RemoteCommand], RemoteRefusal> {
        guard let tab = tabs.first(where: { $0.id == id }) else { return .failure(.noTab) }
        return tab.readOnly ? .failure(.readOnly) : .success([RemoteCommand(name: bigCommands ? String(repeating: "compact", count: 10_000) : "compact", description: "Summarize", source: "builtin")])
    }
    func remoteNotes() -> [RemoteNote] {
        [RemoteNote(id: "n1", tag: "Heads up", headline: "Фикс по догадке", project: "ledger", tab: "a", at: 1_797_145_727, detail: nil, read: notesRead.contains("n1"), times: 1)]
    }
    var bigCommands = false
    var notesRead: Set<String> = []
    func remoteNotesRead(_ ids: Set<String>) { notesRead.formUnion(ids) }
    func remoteClose(_ id: String) -> RemoteRefusal? {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return .noTab }
        if tabs[i].readOnly { return .readOnly }
        tabs.remove(at: i)
        return nil
    }
}

@MainActor
@Test func remotePhoneSeesTabsScreenAndPromptsOnlyAgentTabs() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let tabs = FakeTabs()
    rig.host.source = tabs
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }

    let list = try ask(["t": "tabs", "id": 1])
    let first = try #require((list["tabs"] as? [[String: Any]])?.first)
    #expect(list["id"] as? Int == 1 && first["status"] as? String == "waiting" && first["exit"] as? String == "KZ")
    #expect(first["strict"] as? Bool == true && first["projectPath"] == nil)
    // подзадачи в работе: число у вкладки, у которой они есть, и нет поля у остальных
    let all = try #require(list["tabs"] as? [[String: Any]])
    #expect(first["working"] as? Int == 2 && all.last?["working"] == nil)
    let ring = try #require(first["ring"] as? [[String: Any]])
    #expect(ring.map { $0["state"] as? String } == ["running", "failed"] && ring.first?["id"] as? String == "agent-1" && all.last?["ring"] == nil)

    let screen = try ask(["t": "screen", "id": 2, "tab": "a"])
    let lines = try #require(screen["lines"] as? [String])
    #expect(lines.last == "строка 3999" && lines.count < 4000)  // верх срезан под предел сообщения
    // номер первой строки сдвигается вместе со срезанным верхом
    #expect(screen["first"] as? Int == 1000 + 4000 - lines.count && screen["oldest"] as? Int == 10)
    // запросы всей прокрутки: строка и начало текста, даже если строка запроса срезана с экрана
    let prompts = screen["prompts"] as? [[Any]]
    #expect(prompts?.count == 1 && prompts?[0][0] as? Int == 1200 && prompts?[0][1] as? String == "проверь все")
    let back = try ask(["t": "screen", "id": 22, "tab": "a", "from": 500])
    #expect((back["first"] as? Int ?? 0) >= 500)
    #expect(try ask(["t": "screen", "id": 3, "tab": "zz"])["error"] as? String == "no-tab")

    #expect(try ask(["t": "send", "id": 4, "tab": "a", "text": "проверь\u{1b}[31m\nи закоммить", "req": "r1"])["t"] as? String == "sent")
    #expect(tabs.typed.last?.1 == "\u{1b}[200~проверь[31m\nи закоммить\u{1b}[201~")
    // тот же req после обрыва: агенту второй раз не уходит
    #expect(try ask(["t": "send", "id": 5, "tab": "a", "text": "проверь", "req": "r1"])["repeat"] as? Bool == true)
    #expect(tabs.typed.count == 1)
    // «отправить сразу» доходит до вкладки флагом, без него обычная отправка
    #expect(try ask(["t": "send", "id": 51, "tab": "a", "text": "стоп, сначала тесты", "req": "r1n", "now": true])["t"] as? String == "sent")
    #expect(tabs.sentNow == [false, true])
    #expect(RemoteInput.sendNowChord == ["\u{18}", "\u{13}"])
    #expect(try ask(["t": "send", "id": 6, "tab": "t", "text": "rm -rf /", "req": "r2"])["error"] as? String == "read-only")
    #expect(try ask(["t": "send", "id": 7, "tab": "a", "text": " \u{7} ", "req": "r3"])["error"] as? String == "bad-text")
    #expect(try ask(["t": "key", "id": 8, "tab": "a", "key": "ctrl-c"])["t"] as? String == "ok")
    #expect(tabs.typed.last?.1 == "\u{03}")
    #expect(try ask(["t": "key", "id": 9, "tab": "a", "key": "\u{1b}[2J"])["error"] as? String == "bad-key")
    #expect(try ask(["t": "key", "id": 10, "tab": "t", "key": "esc"])["error"] as? String == "read-only")

    // список меняется: Mac сам присылает его тому, кто его смотрел, и молчит, если ничего не поменялось
    let before = rig.frames.count
    rig.host.refreshTabs()
    #expect(rig.frames.count == before)
    tabs.tabs[0].status = "busy"
    rig.host.refreshTabs()
    let event = try phone.open(try #require(rig.lastData(1)))
    #expect(event["id"] == nil && (event["tabs"] as? [[String: Any]])?.first?["status"] as? String == "busy")
}

/// Заряд и загрузка: только тому, кто их спросил, при изменении и не чаще [RemoteHost.loadEvery].
@MainActor
@Test func remotePhoneGetsTheLoadOfTheMac() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"), access: "answer")])
    let tabs = FakeTabs()
    rig.host.source = tabs
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    #expect(try ask(["t": "hello", "id": 1])["load"] as? Bool == true)
    rig.t += 10
    tabs.load.cpu = 90
    let quiet = rig.frames.count
    rig.host.refreshLoad()
    #expect(rig.frames.count == quiet)  // еще не спрашивал

    tabs.load.cpu = nil
    let first = try ask(["t": "load", "id": 2])
    #expect(first["id"] as? Int == 2 && first["t"] as? String == "load" && first["cpu"] == nil && first["battery"] as? Int == 82)
    #expect(first["ram"] as? Int == 84 && first["ssd"] as? Int == 96 && first["power"] as? Bool == false)
    // процессор измерился: ждать целый период незачем
    tabs.load.cpu = 34
    rig.t += 2
    rig.host.refreshLoad()
    let event = try phone.open(try #require(rig.lastData(1)))
    #expect(event["id"] == nil && event["t"] as? String == "load" && event["cpu"] as? Int == 34)

    let before = rig.frames.count
    tabs.load.battery = 81
    rig.t += 2
    rig.host.refreshLoad()
    #expect(rig.frames.count == before)
    rig.t += 4
    rig.host.refreshLoad()
    #expect(try phone.open(try #require(rig.lastData(1)))["battery"] as? Int == 81)
    let sent = rig.frames.count
    tabs.load.cpu = 35
    rig.t += 6
    rig.host.refreshLoad()
    #expect(rig.frames.count == sent)
}

@Test func remoteInputCleansControlCharacters() {
    #expect(RemoteInput.clean("  ls\r\n-la\u{9b}\u{7f} ") == "ls\n-la")
    #expect(RemoteInput.clean("\u{1b}\u{3}") == nil)
    #expect(RemoteInput.clean(String(repeating: "я", count: 9000)) == nil)
    // Enter уходит отдельно и позже, иначе Claude Code примет его за перевод строки внутри вставки
    #expect(RemoteInput.typed("one") == "one")
    #expect(RemoteInput.typed("a\nb") == "\u{1b}[200~a\nb\u{1b}[201~")
    #expect(RemoteInput.enterDelay("one") >= 0.25 && RemoteInput.enterDelay(String(repeating: "x", count: 16_000)) <= 1)
}

@MainActor
@Test func remoteApprovalHashMatchesTheHook() {
    // тот же вектор, что DIGEST в tests/test_approve.py
    #expect(RemoteApproval.digest(rid: "0123456789abcdef", sid: "11111111-2222-3333-4444-555555555555", tool: "Bash",
                                  text: "rm -rf build", note: "Remove build", warning: "", project: "app")
            == "cb1ef508d66ec5b6e0361822145e242afe36b52cda09773123b6a8c376cdfceb")
    // v2 и cut, title, agent: тот же вектор, что DIGEST2 в tests/test_remote_approve.py
    #expect(RemoteApproval.digest2(rid: "0123456789abcdef", sid: "11111111-2222-3333-4444-555555555555", tool: "Bash",
                                   text: "rm -rf build", note: "Remove build", warning: "", project: "app",
                                   cut: true, title: "Релиз", agent: "agent")
            == "6433f4294fe0fab22507a15267634787c429f30d229a9f61ef241f97b7a0a543")
}

/// Папку requests забили файлами: держится не больше maxPending запросов, host-run первыми.
@MainActor
@Test func remoteApprovalsAreCapped() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-cap-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let ap = RemoteApprovals()
    ap.requestsDir = root + "/req"
    ap.hostRunDir = root + "/host-run"
    ap.answersDir = root + "/ans"
    let t = Date(timeIntervalSince1970: 1_765_500_000)
    ap.now = { t }
    ap.tabFor = { _ in nil }
    ap.hiddenTabs = { [] }
    for dir in [ap.requestsDir, ap.hostRunDir] { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    for i in 0..<(RemoteApprovals.maxPending + 5) {
        let rid = String(format: "%016x", i)
        let obj: [String: Any] = ["rid": rid, "sid": "11111111-2222-3333-4444-555555555555", "tool": "Bash", "text": "ls",
                                  "at": t.timeIntervalSince1970]
        try JSONSerialization.data(withJSONObject: obj).write(to: URL(fileURLWithPath: ap.requestsDir + "/\(rid).json"))
    }
    let host: [String: Any] = ["rid": "ffffffffffffffff", "sid": "", "tool": "host-run", "text": "code", "at": t.timeIntervalSince1970]
    try JSONSerialization.data(withJSONObject: host).write(to: URL(fileURLWithPath: ap.hostRunDir + "/ffffffffffffffff.json"))
    let added = ap.scan().added
    #expect(added.count == RemoteApprovals.maxPending)
    #expect(added.first?.rid == "ffffffffffffffff")
}

@MainActor
@Test func remoteApprovalsPinWhatThePhoneSawAndAnswerWithItsHash() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-approvals-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let ap = RemoteApprovals()
    ap.requestsDir = root + "/req"
    ap.hostRunDir = root + "/host-run"
    ap.answersDir = root + "/ans"
    let t = Date(timeIntervalSince1970: 1_765_500_000)
    ap.now = { t }
    ap.tabFor = { $0 == "11111111-2222-3333-4444-555555555555" ? "TAB" : nil }
    ap.hiddenTabs = { [] }
    try FileManager.default.createDirectory(atPath: ap.requestsDir, withIntermediateDirectories: true)
    func put(_ rid: String, _ obj: [String: Any]) throws {
        try JSONSerialization.data(withJSONObject: obj).write(to: URL(fileURLWithPath: ap.requestsDir + "/\(rid).json"))
    }
    let req: [String: Any] = ["rid": "0123456789abcdef", "sid": "11111111-2222-3333-4444-555555555555", "tool": "Bash",
                              "text": "rm -rf build", "note": "Remove build", "warning": "", "project": "app",
                              "title": "Сессия", "agent": "", "cut": false, "at": t.timeIntervalSince1970]
    try put("0123456789abcdef", req)
    try put("fedcba9876543210", req)                       // rid в файле не совпадает с именем
    try put("bad", req)
    var stale = req; stale["rid"] = "aaaaaaaaaaaaaaaa"; stale["at"] = t.timeIntervalSince1970 - 700
    try put("aaaaaaaaaaaaaaaa", stale)

    let first = ap.scan()
    #expect(first.added.map(\.rid) == ["0123456789abcdef"] && first.added.first?.tab == "TAB")
    // агент переписал файл после того, как телефон его увидел: показанное не меняется
    var forged = req; forged["text"] = "ls"
    try put("0123456789abcdef", forged)
    #expect(ap.scan().added.isEmpty)
    #expect(ap.remoteApprovals().first?.text == "rm -rf build")

    var question = req; question["rid"] = "bbbbbbbbbbbbbbbb"; question["tool"] = "AskUserQuestion"
    question["text"] = #"[{"header":"Повторы","multiSelect":false,"options":[{"description":"","label":"5"}],"question":"Сколько попыток?"}]"#
    try put("bbbbbbbbbbbbbbbb", question)
    let q = try #require(ap.scan().added.first)
    #expect(q.kind == "question" && (q.json["questions"] as? [[String: Any]])?.first?["question"] as? String == "Сколько попыток?")
    #expect(ap.remoteAnswer("bbbbbbbbbbbbbbbb", allow: true, answers: ["Сколько попыток?": "5"]))
    let qa = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: ap.answersDir + "/bbbbbbbbbbbbbbbb.json"))) as! [String: Any]
    #expect(qa["answers"] as? [String: String] == ["Сколько попыток?": "5"])

    #expect(ap.remoteAnswer("0123456789abcdef", allow: true))
    let answer = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: ap.answersDir + "/0123456789abcdef.json"))) as! [String: Any]
    #expect(answer["decision"] as? String == "allow")
    #expect(answer["hash"] as? String == "cb1ef508d66ec5b6e0361822145e242afe36b52cda09773123b6a8c376cdfceb")
    #expect(answer["hash2"] as? String == RemoteApproval.digest2(rid: "0123456789abcdef", sid: "11111111-2222-3333-4444-555555555555",
                                                                 tool: "Bash", text: "rm -rf build", note: "Remove build", warning: "",
                                                                 project: "app", cut: false, title: "Сессия", agent: ""))
    #expect(!ap.remoteAnswer("1111111111111111", allow: true))

    // хук ушел: запрос пропадает с телефона, ответ стирает приложение
    try FileManager.default.removeItem(atPath: ap.requestsDir + "/0123456789abcdef.json")
    #expect(ap.scan().gone == ["0123456789abcdef"])
    #expect(!FileManager.default.fileExists(atPath: ap.answersDir + "/0123456789abcdef.json"))
    #expect(!ap.remoteAnswer("0123456789abcdef", allow: true))

    ap.writeState(on: true, phones: 2)
    let state = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: ap.answersDir + "/state.json"))) as! [String: Any]
    #expect(state["on"] as? Bool == true && state["phones"] as? Int == 2)
}

@MainActor
@Test func remoteApprovalsCarryHostRunRequestsFromTheRunnerOnly() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-hostrun-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let ap = RemoteApprovals()
    ap.requestsDir = root + "/req"
    ap.hostRunDir = root + "/host-run"
    ap.answersDir = root + "/ans"
    let t = Date(timeIntervalSince1970: 1_765_500_000)
    ap.now = { t }
    ap.tabFor = { _ in "TAB" }
    ap.hiddenTabs = { [] }
    for dir in [ap.requestsDir, ap.hostRunDir] { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    let req: [String: Any] = ["rid": "0123456789abcdef", "sid": "", "tool": "host-run", "text": "\"ios\": {\"cwd\": \"~/x\"}",
                              "note": "The command runs outside the sandbox", "warning": "", "project": "host-run",
                              "title": "A session wants a new host-run command", "agent": "host-run", "cut": false, "at": t.timeIntervalSince1970]
    try JSONSerialization.data(withJSONObject: req).write(to: URL(fileURLWithPath: ap.hostRunDir + "/0123456789abcdef.json"))
    // такой же запрос из папки хуков, куда пишет песочница, не принимается
    var fake = req; fake["rid"] = "fedcba9876543210"
    try JSONSerialization.data(withJSONObject: fake).write(to: URL(fileURLWithPath: ap.requestsDir + "/fedcba9876543210.json"))

    let scan = ap.scan()
    let a = try #require(scan.added.first)
    #expect(scan.added.count == 1 && a.rid == "0123456789abcdef" && a.tab == nil && a.kind == "permission")
    #expect(ap.remoteAnswer("0123456789abcdef", allow: true))
    let answer = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: ap.answersDir + "/0123456789abcdef.json"))) as! [String: Any]
    #expect(answer["hash"] as? String == RemoteApproval.digest(rid: "0123456789abcdef", sid: "", tool: "host-run", text: req["text"] as! String,
                                                               note: req["note"] as! String, warning: "", project: "host-run"))
}

@MainActor
final class FakeApprovals: RemoteApprovalSource {
    var list: [RemoteApproval] = []
    var answered: [(String, Bool)] = []
    var answers: [String: String]?
    var message: String?
    func remoteApprovals() -> [RemoteApproval] { list }
    func remoteAnswer(_ rid: String, allow: Bool, answers: [String: String]?, message: String?) -> Bool {
        guard list.contains(where: { $0.rid == rid }) else { return false }
        answered.append((rid, allow))
        self.answers = answers
        self.message = message
        return true
    }
}

@MainActor
@Test func remotePhoneSeesAndAnswersApprovals() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let fake = FakeApprovals()
    let a = RemoteApproval(rid: "0123456789abcdef", sid: "s", tool: "Bash", text: "rm -rf build", note: "", cut: false,
                           warning: "рекурсивное удаление", project: "app", title: "", agent: "", at: 1, tab: "TAB")
    fake.list = [a]
    rig.host.approvals = fake
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    let list = try ask(["t": "approvals", "id": 1])
    #expect((list["approvals"] as? [[String: Any]])?.first?["warning"] as? String == "рекурсивное удаление")
    #expect(try ask(["t": "approval", "id": 2, "rid": "0123456789abcdef", "decision": "allow"])["t"] as? String == "ok")
    #expect(fake.answered.first?.1 == true)
    #expect(try ask(["t": "approval", "id": 3, "rid": "ffffffffffffffff", "decision": "deny"])["error"] as? String == "gone")
    #expect(try ask(["t": "approval", "id": 4, "rid": "0123456789abcdef", "decision": "maybe"])["error"] as? String == "bad-request")

    #expect(try ask(["t": "approval", "id": 5, "rid": "0123456789abcdef", "decision": "allow",
                     "answers": ["Сколько попыток?": "5"]])["t"] as? String == "ok")
    #expect(fake.answers == ["Сколько попыток?": "5"])
    #expect(try ask(["t": "approval", "id": 6, "rid": "0123456789abcdef", "decision": "allow",
                     "answers": ["q": 5]])["error"] as? String == "bad-request")
    #expect(try ask(["t": "approval", "id": 7, "rid": "0123456789abcdef", "decision": "deny",
                     "message": "Сначала тесты"])["t"] as? String == "ok")
    #expect(fake.message == "Сначала тесты")

    rig.host.approvalsChanged(added: [], gone: ["0123456789abcdef"])
    let ev = try phone.open(try #require(rig.lastData(1)))
    #expect(ev["t"] as? String == "approval-gone" && ev["rid"] as? String == "0123456789abcdef")
}

@MainActor
@Test func remotePhoneRegistersItsPushToken() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    #expect(try ask(["t": "push", "id": 1, "token": "abc:DEF_123-x"])["t"] as? String == "ok")
    #expect(rig.saved.last?.first?.fcm == "abc:DEF_123-x")
    #expect(try ask(["t": "push", "id": 2, "token": "a b"])["error"] as? String == "bad-request")
    // ключ push: ровно 32 байта base64url
    let key = Data(repeating: 7, count: 32).b64u
    #expect(try ask(["t": "push", "id": 5, "token": "abc", "key": key])["t"] as? String == "ok")
    #expect(rig.saved.last?.first?.pushKey == key)
    #expect(try ask(["t": "push", "id": 6, "token": "abc", "key": "short"])["error"] as? String == "bad-request")
    #expect(try ask(["t": "push", "id": 3, "token": ""])["t"] as? String == "ok")
    #expect(rig.saved.last?.first?.fcm == nil && rig.saved.last?.first?.pushKey == nil)
    #expect(rig.host.watchingPhones.isEmpty)
    _ = try ask(["t": "approvals", "id": 4])
    #expect(rig.host.watchingPhones.isEmpty)  // без источника запросов канал не считается смотрящим
}


@MainActor
@Test func remotePhoneStartsAndClosesSessionsAndGoesDirectOnlyWhenAsked() async throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let tabs = FakeTabs()
    rig.host.source = tabs
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    let projects = try #require(try ask(["t": "projects", "id": 1])["projects"] as? [[String: Any]])
    let pid = try #require(projects.first?["id"] as? String)
    #expect(pid.count == 16 && projects.first?["path"] == nil)  // без пути с именем пользователя
    #expect(try ask(["t": "new", "id": 2, "project": pid, "agent": "codex", "text": "тесты"])["tab"] as? String == "new")
    #expect(try ask(["t": "new", "id": 3, "project": pid, "agent": "bash"])["error"] as? String == "bad-agent")
    #expect(try ask(["t": "new", "id": 4, "project": "nope", "agent": "claude"])["error"] as? String == "no-project")
    // Ori: Mac говорит, какие агенты у него есть и какая модель Ori по умолчанию; без модели Ori не открывается
    let hello = try ask(["t": "hello", "id": 50])
    #expect(hello["agents"] as? [String] == ["claude", "codex", "agy", "ori"] && hello["oriModel"] == nil)
    #expect(try ask(["t": "new", "id": 51, "project": pid, "agent": "ori"])["error"] as? String == "no-model")
    tabs.tabs.removeAll { $0.id == "new" }
    #expect(try ask(["t": "new", "id": 52, "project": pid, "agent": "ori", "model": "nvidia/nemotron-3-ultra-550b-a55b:free"])["tab"] as? String == "new")
    #expect(tabs.openedModel == "nvidia/nemotron-3-ultra-550b-a55b:free")
    tabs.tabs.removeAll { $0.id == "new" }
    tabs.oriModel = "google/gemini-3.8-flash"
    #expect(try ask(["t": "hello", "id": 53])["oriModel"] as? String == "google/gemini-3.8-flash")
    #expect(try ask(["t": "new", "id": 54, "project": pid, "agent": "ori"])["tab"] as? String == "new")
    tabs.tabs.removeAll { $0.id == "new" }
    // маршруты для выбора на телефоне: подписки и умолчания агентов и браузера
    let routes = try #require(try ask(["t": "projects", "id": 20])["routes"] as? [String: Any])
    #expect((routes["subs"] as? [[String: Any]])?.map { $0["name"] as? String } == ["main", "work"])
    let defaults = try #require(routes["defaults"] as? [String: [String: Any]])
    #expect(defaults["claude"]?["via"] as? String == "work" && defaults["agy"]?["mode"] as? String == "ask" && defaults["codex"]?["via"] == nil)
    tabs.directDefault = true
    #expect(try ask(["t": "new", "id": 5, "project": pid, "agent": "claude"])["error"] as? String == "route")
    // выбранный на телефоне маршрут не зависит от умолчания «напрямую»: сессия все равно идет через proxy
    tabs.tabs.removeAll { $0.id == "new" }
    #expect(try ask(["t": "new", "id": 21, "project": pid, "agent": "claude", "via": "main"])["tab"] as? String == "new")
    #expect(tabs.openedVia == .some("main"))
    // напрямую только по явному полю; спорные поля не угадываются
    tabs.tabs.removeAll { $0.id == "new" }
    #expect(hello["direct"] as? Bool == true)
    for wrong: [String: Any] in [["direct": true, "via": "main"], ["direct": false], ["direct": "yes"], ["via": 1]] {
        let msg = ["t": "new", "id": 22, "project": pid, "agent": "claude"].merging(wrong) { $1 }
        #expect(try ask(msg)["error"] as? String == "bad-request", "\(wrong)")
    }
    #expect(tabs.openedRoute == .proxy("main"))
    #expect(try ask(["t": "new", "id": 23, "project": pid, "agent": "claude", "direct": true])["tab"] as? String == "new")
    #expect(tabs.openedRoute == .direct && tabs.tabs.last?.direct == true)
    // файл к первому запросу: вкладки еще нет, проект должен быть из списка
    let file: [String: Any] = ["t": "file", "id": 24, "req": "r1", "name": "a.txt", "size": 1, "part": 0, "parts": 1, "data": "AQ=="]
    #expect(try ask(file.merging(["project": "nope"]) { $1 })["error"] as? String == "no-project")
    #expect(try ask(file.merging(["project": pid, "tab": "a"]) { $1 })["error"] as? String == "bad-request")
    #expect((try ask(file.merging(["project": pid]) { $1 })["path"] as? String)?.hasSuffix("/a.txt") == true)
    // контекст Codex в Claude: каким маршрутом, человек видел в вопросе
    #expect(try ask(["t": "move-to-claude", "id": 25, "tab": "a"])["error"] as? String == "bad-request")
    #expect(try ask(["t": "move-to-claude", "id": 26, "tab": "a", "direct": true])["error"] as? String == "gone")
    #expect(try ask(["t": "move-to-claude", "id": 27, "tab": "a", "direct": false])["tab"] as? String == "moved")
    #expect(try ask(["t": "close", "id": 6, "tab": "t"])["error"] as? String == "read-only")
    #expect(try ask(["t": "close", "id": 7, "tab": "new"])["t"] as? String == "ok")
    #expect(!tabs.tabs.contains { $0.id == "new" })
    #expect(try ask(["t": "key", "id": 8, "tab": "a", "key": "y"])["t"] as? String == "ok")
    #expect(try ask(["t": "tab-set", "id": 30, "tab": "a", "awake": true])["t"] as? String == "ok")
    #expect(tabs.setCalls.last?.1 == true && tabs.setCalls.last?.2 == nil)
    #expect(try ask(["t": "tab-resume", "id": 32, "tab": "a"])["t"] as? String == "ok" && tabs.tabResumes == ["a"])
    #expect(try ask(["t": "tab-resume", "id": 33, "tab": "t"])["error"] as? String == "read-only")
    #expect(try ask(["t": "tab-resume", "id": 34, "tab": "zzz"])["error"] as? String == "no-tab")
    #expect(try ask(["t": "hello", "id": 35])["tabResume"] as? Bool == true)
    // порядок вкладок: место по соседу, повтор ничего не сдвигает
    #expect(try ask(["t": "hello", "id": 40])["tabMove"] as? Bool == true)
    let order = tabs.tabs.map(\.id), last = try #require(order.last), first = try #require(order.first)
    for id in [41, 42] {
        #expect(try ask(["t": "tab-move", "id": id, "tab": first, "after": last])["t"] as? String == "ok")
        #expect(tabs.tabs.map(\.id) == Array(order.dropFirst()) + [first])
    }
    #expect(try ask(["t": "tab-move", "id": 43, "tab": first, "before": order[1]])["t"] as? String == "ok" && tabs.tabs.map(\.id) == order)
    #expect(try ask(["t": "tab-move", "id": 44, "tab": first])["error"] as? String == "bad-request")
    #expect(try ask(["t": "tab-move", "id": 45, "tab": first, "after": last, "before": last])["error"] as? String == "bad-request")
    #expect(try ask(["t": "tab-move", "id": 46, "tab": first, "after": "zzz"])["error"] as? String == "no-tab")
    // перезапуск: ответ сразу, сам перезапуск чуть позже, когда ответ уже ушел
    #expect(try ask(["t": "app-restart", "id": 40])["t"] as? String == "ok")
    #expect(tabs.restarts == 0)
    try await Task.sleep(for: .milliseconds(800))
    #expect(tabs.restarts == 1)
    #expect(try ask(["t": "tab-set", "id": 31, "tab": "t", "strict": true])["error"] as? String == "read-only")
    #expect(try ask(["t": "history", "id": 9, "tab": "a"])["items"] as? [String] == ["второй", "первый"])
    #expect(try ask(["t": "history", "id": 10, "tab": "t"])["error"] as? String == "read-only")
    #expect(try ask(["t": "icon", "id": 11, "icon": "abc"])["png"] as? String == "iVBORw==")
    #expect(try ask(["t": "icon", "id": 12, "icon": "zzz"])["error"] as? String == "no-icon")
    #expect((try ask(["t": "commands", "id": 14, "tab": "a"])["items"] as? [[String: Any]])?.first?["name"] as? String == "compact")
    #expect(try ask(["t": "commands", "id": 15, "tab": "t"])["error"] as? String == "read-only")
    let notes = try #require(try ask(["t": "notes", "id": 13])["items"] as? [[String: Any]])
    #expect(notes.first?["headline"] as? String == "Фикс по догадке" && notes.first?["tab"] as? String == "a")
    #expect(notes.first?["read"] as? Bool == false)
    let abilities = try ask(["t": "hello", "id": 40])
    #expect(abilities["notesRead"] as? Bool == true && abilities["flows"] as? Bool == true)
    #expect(try ask(["t": "notes-read", "id": 41])["error"] as? String == "bad-request")
    // ответ, а следом список заметок с новой отметкой и изменившиеся вкладки: их получат все устройства
    let before = rig.frames.count
    rig.data(1, try phone.seal(["t": "notes-read", "id": 42, "ids": ["n1"]]))
    let replies = try rig.frames[before...].map { try phone.open(Data($0.dropFirst(5))) }
    #expect(replies.first?["t"] as? String == "ok" && replies.first?["id"] as? Int == 42)
    let pushed = replies.first { $0["t"] as? String == "notes" }
    #expect(pushed?["id"] == nil && (pushed?["items"] as? [[String: Any]])?.first?["read"] as? Bool == true)
    #expect((try ask(["t": "notes", "id": 43])["items"] as? [[String: Any]])?.first?["read"] as? Bool == true)
}

@Test func headsUpRemembersRemoteReadsOnlyForNotesItHas() {
    #expect(HeadsUpStore.merge(["a", "old"], ["b", "чужая"], alive: ["a", "b", "c"]) == ["a", "b"])
    let e = HeadsUpData.Entry(ts: 5, headline: "x", project: nil, cwd: nil, session: nil, tag: nil, times: nil, detail: nil, read: nil)
    #expect(!RemoteNote.from(e, tab: nil).read && RemoteNote.from(e, tab: nil, read: true).read)
}

@MainActor
@Test func remotePhoneListsAndResumesSavedSessions() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let tabs = FakeTabs()
    rig.host.source = tabs
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    let pid = RemoteProject.id("/Users/x/ledger")
    let all = try ask(["t": "sessions", "id": 1, "project": pid])
    #expect(all["t"] as? String == "sessions" && all["project"] as? String == pid)
    let items = try #require(all["items"] as? [[String: Any]])
    #expect(items.map { $0["id"] as? String } == ["s1", "s2"])
    #expect(items[0]["tab"] as? String == "a" && items[0]["branch"] as? String == "main" && items[0]["elsewhere"] == nil)
    #expect(items[1]["elsewhere"] as? Bool == true && items[1]["tab"] == nil && items[1]["branch"] == nil)
    #expect((try ask(["t": "sessions", "id": 2, "project": pid, "agent": "codex"])["items"] as? [[String: Any]])?.count == 1)
    #expect(try ask(["t": "sessions", "id": 3, "project": "nope"])["error"] as? String == "no-project")
    // открытая сессия: ее вкладка; идущая в другом окне: live; новая: запуск с выбранным маршрутом
    #expect(try ask(["t": "new", "id": 4, "project": pid, "agent": "claude", "resume": "s1"])["tab"] as? String == "a")
    #expect(try ask(["t": "new", "id": 5, "project": pid, "agent": "codex", "resume": "s2"])["error"] as? String == "live")
    #expect(try ask(["t": "new", "id": 6, "project": pid, "agent": "claude", "resume": "s3", "via": ""])["tab"] as? String == "r3")
    #expect(tabs.resumed.first?.0 == "s3" && tabs.resumed.first?.1 == .proxy(""))
    #expect(try ask(["t": "new", "id": 7, "project": pid, "agent": "claude", "resume": "zz"])["error"] as? String == "gone")
    // запрос вместе с продолжением не принимается, а без resume new открывает новую сессию как раньше
    #expect(try ask(["t": "new", "id": 8, "project": pid, "agent": "claude", "resume": "s3", "text": "привет"])["error"] as? String == "bad-request")
    #expect(try ask(["t": "new", "id": 9, "project": pid, "agent": "claude", "resume": ""])["error"] as? String == "bad-request")
    #expect(tabs.resumed.count == 1)
}

@MainActor
@Test func remotePhoneTranslatesWithTheMacKey() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let tabs = FakeTabs()
    rig.host.source = tabs
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    let hello = try ask(["t": "hello", "id": 1])
    #expect(hello["translate"] as? Bool == true && hello["restart"] as? Bool == true)
    let done = try ask(["t": "translate", "id": 2, "text": "проверь тесты"])
    #expect(done["t"] as? String == "translated" && done["text"] as? String == "check the tests" && done["reason"] == nil)
    let skipped = try ask(["t": "translate", "id": 3, "text": "/compact"])
    #expect(skipped["text"] == nil && skipped["reason"] as? String == "слэш-команда")
    #expect(try ask(["t": "translate", "id": 4, "text": "  "])["error"] as? String == "bad-text")
    // без ключа на Mac кнопки нет, а запрос получает no-key
    tabs.translateKey = false
    #expect(try ask(["t": "hello", "id": 5])["translate"] == nil)
    #expect(try ask(["t": "translate", "id": 6, "text": "привет"])["error"] as? String == "no-key")
}

@MainActor
@Test func remotePhoneTakesQueuedMessageBack() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let tabs = FakeTabs()
    rig.host.source = tabs
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    #expect(try ask(["t": "hello", "id": 1])["queueEdit"] as? Bool == true)
    #expect(RemoteMacHello(try ask(["t": "hello", "id": 1])).keys == ["ctrl-o", "ctrl-e", "send-now"])
    #expect(RemoteMacHello().keys.isEmpty)
    let taken = try ask(["t": "queue-edit", "id": 2, "tab": "a"])
    #expect(taken["t"] as? String == "queue-text" && taken["text"] as? String == "fix the flaky test")
    #expect(try ask(["t": "queue-edit", "id": 3, "tab": "a"])["error"] as? String == "gone")
    #expect(try ask(["t": "queue-edit", "id": 4, "tab": "zz"])["error"] as? String == "no-tab")
    // с номером: ответ потерялся, и повтор получает тот же текст
    tabs.queue = "второе"
    #expect(try ask(["t": "queue-edit", "id": 5, "tab": "a", "req": "q1"])["repeat"] == nil)
    let again = try ask(["t": "queue-edit", "id": 6, "tab": "a", "req": "q1"])
    #expect(again["text"] as? String == "второе" && again["repeat"] as? Bool == true && tabs.queueBack.isEmpty)
    #expect(try ask(["t": "queue-edit", "id": 7, "tab": "a", "req": "q2"])["error"] as? String == "gone")
}

/// Связь оборвалась, пока текст забирали из очереди: он достается повтору, а если телефон не вернулся, полю вкладки.
@MainActor
@Test func queuedMessageIsNotLostWithTheConnection() async throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))]), tabs = FakeTabs()
    rig.host.source = tabs
    rig.host.queueHold = 0.05
    tabs.queueSlow = true
    func connect(_ sid: UInt32) throws {
        rig.t = rig.t.addingTimeInterval(1)
        rig.open(sid)
        rig.data(sid, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
        try phone.finish(try #require(rig.lastData(sid)))
    }
    func take(_ sid: UInt32, _ text: String, req: String? = nil) throws {
        tabs.queue = text
        rig.data(sid, try phone.seal(["t": "queue-edit", "id": 1, "tab": "a"].merging(req.map { ["req": $0] } ?? [:]) { a, _ in a }))
    }
    // старый телефон без номера: повтора не будет, текст сразу возвращается в поле
    try connect(1)
    try take(1, "первое")
    rig.host.receive(RelayFrame.sid(RelayFrame.close, 1))
    tabs.queueDone?()
    #expect(tabs.queueBack == ["a первое"])

    // повтор пришел, пока текст еще забирают: ответ уходит в новый канал
    try connect(2)
    try take(2, "второе", req: "q1")
    rig.host.receive(RelayFrame.sid(RelayFrame.close, 2))
    try connect(3)
    rig.data(3, try phone.seal(["t": "queue-edit", "id": 7, "tab": "a", "req": "q1"]))
    tabs.queueDone?()
    let late = try phone.open(try #require(rig.lastData(3)))
    #expect(late["text"] as? String == "второе" && late["id"] as? Int == 7)

    // и после того, как его забрали: в поле он уже не встает
    try take(3, "третье", req: "q2")
    rig.host.receive(RelayFrame.sid(RelayFrame.close, 3))
    tabs.queueDone?()
    try connect(4)
    rig.data(4, try phone.seal(["t": "queue-edit", "id": 8, "tab": "a", "req": "q2"]))
    let kept = try phone.open(try #require(rig.lastData(4)))
    #expect(kept["text"] as? String == "третье" && kept["repeat"] as? Bool == true)
    try await Task.sleep(for: .milliseconds(150))
    #expect(tabs.queueBack == ["a первое"])

    // телефон не вернулся
    try take(4, "четвертое", req: "q3")
    rig.host.receive(RelayFrame.sid(RelayFrame.close, 4))
    tabs.queueDone?()
    #expect(tabs.queueBack.count == 1)
    for _ in 0..<200 where tabs.queueBack.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(tabs.queueBack.last == "a четвертое")
}

/// Ответ ушел, а канал к этому времени уже умер молча: телефон в нем больше ничего не прислал, и текст возвращается.
@MainActor
@Test func queuedMessageComesBackWhenTheAnswerWasLost() async throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))]), tabs = FakeTabs()
    rig.host.source = tabs
    rig.host.queueHold = 0.05
    func connect(_ sid: UInt32) throws {
        rig.t = rig.t.addingTimeInterval(1)
        rig.open(sid)
        rig.data(sid, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
        try phone.finish(try #require(rig.lastData(sid)))
    }
    func say(_ sid: UInt32, _ message: [String: Any]) throws -> [String: Any] {
        rig.data(sid, try phone.seal(message.merging(["id": 1]) { $1 }))
        return try phone.open(try #require(rig.lastData(sid)))
    }
    func close(_ sid: UInt32) { rig.host.receive(RelayFrame.sid(RelayFrame.close, sid)) }
    // старый телефон без номера
    try connect(1)
    tabs.queue = "первое"
    #expect(try say(1, ["t": "queue-edit", "tab": "a"])["text"] as? String == "первое")
    close(1)
    #expect(tabs.queueBack == ["a первое"])

    // после ответа телефон отозвался: текст у него, и обрыв ничего не меняет
    try connect(2)
    tabs.queue = "второе"
    _ = try say(2, ["t": "queue-edit", "tab": "a"])
    _ = try say(2, ["t": "hello"])
    close(2)
    #expect(tabs.queueBack.count == 1)

    // с номером: повтор пришел раньше, чем старый канал признали мертвым, и в поле текст не встает
    try connect(3)
    tabs.queue = "третье"
    _ = try say(3, ["t": "queue-edit", "tab": "a", "req": "q1"])
    try connect(4)
    #expect(try say(4, ["t": "queue-edit", "tab": "a", "req": "q1"])["text"] as? String == "третье")
    _ = try say(4, ["t": "hello"])
    close(3)
    try await Task.sleep(for: .milliseconds(150))
    #expect(tabs.queueBack.count == 1)

    // повтора не было, а вместе с каналом пропал и ретранслятор
    tabs.queue = "четвертое"
    _ = try say(4, ["t": "queue-edit", "tab": "a", "req": "q2"])
    rig.host.disconnected()
    for _ in 0..<200 where tabs.queueBack.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(tabs.queueBack.last == "a четвертое")
}

@Test func remoteModelReadsClaudeTranscript() {
    #expect(RemoteModels.claudeName("claude-opus-5-6") == "Opus 5.6")
    #expect(RemoteModels.claudeName("claude-haiku-4-5-20251001") == "Haiku 4.5")
    #expect(RemoteModels.claudeName("claude-fable-6[1m]") == "Fable 6")
    #expect(RemoteModels.claudeName("vendor/some-model") == "vendor/some-model")
    func line(_ s: String) -> RemoteModel? { RemoteModels.claudeLine(Data(s.utf8)) }
    #expect(line(#"{"type":"assistant","effort":"high","message":{"model":"claude-opus-5-6","content":[]}}"#) == RemoteModel(name: "Opus 5.6", effort: "high"))
    #expect(line(#"{"type":"assistant","message":{"model":"<synthetic>"}}"#) == nil)
    #expect(line(#"{"type":"assistant","isSidechain":true,"message":{"model":"claude-haiku-5-5"}}"#) == nil)
    let set = "<local-command-stdout>Set model to `Opus 5.6 (default)` and saved as your default for new sessions</local-command-stdout>"
    #expect(line(#"{"type":"user","message":{"role":"user","content":"\#(set)"}}"#) == RemoteModel(name: "Opus 5.6"))
    #expect(line(#"{"type":"system","subtype":"local_command","content":"\#(set)"}"#) == RemoteModel(name: "Opus 5.6"))
    // та же фраза в запросе или в выводе инструмента о модели не говорит
    #expect(line(#"{"type":"user","message":{"content":"почему \#(set)"}}"#) == nil)
    #expect(line(#"{"type":"user","message":{"content":[{"type":"tool_result","content":"\#(set)"}]}}"#) == nil)
}

@Test func remoteModelReadsCodexAndKeepsItsSpeed() {
    let models = RemoteModels.codexCatalog(Data(#"""
    {"models":[{"slug":"gpt-6-sol","display_name":"GPT-6-Sol","visibility":"list","priority":2,"supported_reasoning_levels":[{"effort":"low"},{"effort":"high"}]},
     {"slug":"gpt-6-sol-max","display_name":"GPT-6-Sol Max","visibility":"list","priority":1,"supported_reasoning_levels":[{"effort":"max"}]},
     {"slug":"hidden","display_name":"Hidden","visibility":"hide","priority":0},
     {"slug":"bad slug; rm","display_name":"Bad","visibility":"list","priority":3}]}
    """#.utf8))
    #expect(models.map(\.slug) == ["gpt-6-sol-max", "gpt-6-sol"])
    let sol = RemoteModels.codexFooter(["› ", "────", "  GPT-6-Sol high fast · ~/ledger", "  ← for agents · ? for shortcuts"], models)
    #expect(sol == .init(model: RemoteModel(name: "GPT-6-Sol", effort: "high"), fast: true))
    #expect(RemoteModels.codexFooter(["  GPT-6-Sol Max max · ~/ledger"], models) == .init(model: RemoteModel(name: "GPT-6-Sol Max", effort: "max"), fast: false))
    #expect(RemoteModels.codexFooter(["• Model changed to gpt-6-sol", "› "], models) == nil)
    let applied = #"{"type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"gpt-6-sol","service_tier":"default","reasoning_effort":"low"}}}"#
    #expect(RemoteModels.codexLine(Data(applied.utf8), models) == .init(model: RemoteModel(name: "GPT-6-Sol", effort: "low"), fast: false))
    let turn = #"{"type":"turn_context","payload":{"model":"gpt-9","effort":"high"}}"#
    #expect(RemoteModels.codexLine(Data(turn.utf8), models) == .init(model: RemoteModel(name: "gpt-9", effort: "high"), fast: false))

    func command(_ id: String, _ now: RemoteModels.CodexNow?) -> String? { RemoteModels.command(agent: "codex", id: id, now: now, codex: models) }
    #expect(command("gpt-6-sol", sol) == "/model gpt-6-sol --reasoning=high --speed=priority")
    // такого усилия у модели нет, скорость неизвестна
    #expect(command("gpt-6-sol-max", sol) == "/model gpt-6-sol-max --speed=priority")
    #expect(command("gpt-6-sol", nil) == "/model gpt-6-sol --speed=standard")
    #expect(command("hidden", nil) == nil)
    #expect(RemoteModels.command(agent: "claude", id: "opus", now: nil, codex: []) == "/model opus")
    #expect(RemoteModels.command(agent: "claude", id: "opus\n/exit", now: nil, codex: []) == nil)
    #expect(RemoteModels.items(agent: "claude", now: RemoteModel(name: "Opus 5.6"), codex: []).filter(\.on).map(\.id) == ["opus"])
    #expect(RemoteModels.items(agent: "codex", now: sol?.model, codex: models).filter(\.on).map(\.id) == ["gpt-6-sol"])
}

@Test func remoteEffortLevelsAndCommands() throws {
    let all = ["low", "medium", "high", "xhigh", "max"]
    #expect(["Fable 5.2", "Opus 5.6", "Opus 4.7", "Sonnet 5", "Haiku 5.5", "Opus", nil].allSatisfy { RemoteModels.claudeEfforts($0) == all })
    #expect(["Opus 4.6", "Sonnet 4.6"].allSatisfy { RemoteModels.claudeEfforts($0) == ["low", "medium", "high", "max"] })
    #expect(["Opus 4.5", "Haiku 4.5", "vendor/some-model"].allSatisfy { RemoteModels.claudeEfforts($0).isEmpty })
    func claude(_ level: String, _ name: String) -> String? {
        RemoteModels.effortCommand(agent: "claude", effort: level, now: nil, claude: RemoteModel(name: name), codex: [])
    }
    #expect(claude("max", "Opus 5.6") == "/effort max")
    #expect(claude("xhigh", "Opus 4.6") == nil && claude("high\n/exit", "Opus 5.6") == nil && claude("", "Opus 5.6") == nil)

    // Codex меняет усилие той же командой, что и модель, скорость остается
    let models = [RemoteModels.CodexModel(slug: "gpt-6-sol", name: "GPT-6-Sol", efforts: ["low", "high", "bad; rm"])]
    let now = RemoteModels.CodexNow(model: RemoteModel(name: "GPT-6-Sol", effort: "low"), fast: true)
    #expect(RemoteModels.efforts(agent: "codex", now: now.model, codex: models) == ["low", "high"])
    #expect(RemoteModels.effortCommand(agent: "codex", effort: "high", now: now, claude: nil, codex: models) == "/model gpt-6-sol --reasoning=high --speed=priority")
    #expect(RemoteModels.effortCommand(agent: "codex", effort: "max", now: now, claude: nil, codex: models) == nil)
    #expect(RemoteModels.effortCommand(agent: "codex", effort: "high", now: nil, claude: nil, codex: models) == nil)

    let list = RemoteModelList(wire: ["items": [["id": "opus", "name": "Opus"]], "efforts": ["low", "low", "/exit", 5, "max"]])
    #expect(list.efforts == ["low", "max"] && list.items.count == 1)
    #expect(RemoteModelList(wire: list.json) == list && RemoteModelList(wire: ["items": []]).efforts.isEmpty)
}

@Test func remoteEffortPickedAfterTheLastAnswerWins() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jsonl")
    defer { try? FileManager.default.removeItem(at: file) }
    func model(_ lines: String...) throws -> RemoteModel? {
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return RemoteModels.claude(in: file.path)
    }
    func set(_ text: String) -> String { #"{"type":"user","message":{"role":"user","content":"<local-command-stdout>\#(text)</local-command-stdout>"}}"# }
    let answer = #"{"type":"assistant","effort":"high","message":{"model":"claude-opus-5-6","content":[]}}"#
    let medium = set("Set effort level to medium (saved as your default for new sessions): Balanced approach · Ultracode off")
    let max = set("Set effort level to max (this session only): Maximum capability")
    #expect(try model(answer, medium, max) == RemoteModel(name: "Opus 5.6", effort: "max"))
    #expect(try model(medium, answer) == RemoteModel(name: "Opus 5.6", effort: "high"))
    #expect(try model(answer, set("Set model to `Sonnet 5.6`"), medium) == RemoteModel(name: "Sonnet 5.6", effort: "medium"))
    // та же фраза в запросе об усилии не говорит
    #expect(try model(answer, #"{"type":"user","message":{"content":"Set effort level to low"}}"#)?.effort == "high")
}

@Test func remoteQueueSeenOnClaudeScreen() {
    let rule = String(repeating: "─", count: 40)
    #expect(RemoteQueue.queued(["❯ fix the flaky test", "  ⎿  Queued · ctrl+x ctrl+s to send now", rule, "❯ ", rule]))
    #expect(RemoteQueue.queued(["❯ fix it", "  ⎿  click to send now"]))
    #expect(RemoteQueue.queued([rule, "❯ Press up to edit queued messages", rule]))
    #expect(!RemoteQueue.queued(["⏺ Queued work is done", "❯ send now", rule]))
    #expect(RemoteQueue.selecting(["❯ Press Enter to edit the selected message, or up again for an older one"]))
    #expect(!RemoteQueue.selecting(["❯ Press up to select a queued message to edit, or Enter to send them now"]))
}

@Test func remoteSessionsNewestFirstWithTabAndElsewhere() {
    func s(_ id: String, _ title: String, _ mtime: Double, agent: String? = nil, branch: String = "") -> AppState.Session {
        AppState.Session(id: id, cwd: "/p", title: title, branch: branch, mtime: mtime, size: 1, running: false, cwdExists: true, agent: agent)
    }
    let list = RemoteSession.list([s("a", "старая", 10), s("b", "  две\nстроки ", 30, agent: "codex", branch: "dev"), s("c", "", 20)],
                                  tabs: ["c": "T1"], elsewhere: ["b", "c"], limit: 2)
    #expect(list.map(\.id) == ["b", "c"])
    #expect(list[0].title == "две строки" && list[0].agent == "codex" && list[0].branch == "dev" && list[0].elsewhere && list[0].at == 30)
    // открытая во вкладке, видной телефону, не считается идущей где-то еще
    #expect(list[1].tab == "T1" && !list[1].elsewhere && list[1].branch == nil && list[1].agent == "claude")
}

@Test func remoteHistoryIsThisProjectNewestFirst() {
    func line(_ o: [String: Any]) -> Substring {
        Substring(String(decoding: try! JSONSerialization.data(withJSONObject: o), as: UTF8.self))
    }
    let lines = [
        line(["display": "старый", "project": "/p", "pastedContents": [:]]),
        line(["display": "чужой", "project": "/other", "pastedContents": [:]]),
        line(["display": "смотри [Pasted text #1 +3 lines] тут", "project": "/p",
              "pastedContents": ["1": ["id": 1, "type": "text", "content": "a\nb\nc"]]]),
        line(["display": "новый", "project": "/p", "pastedContents": [:]]),
        line(["display": "новый", "project": "/p", "pastedContents": [:]]),
        "не json",
    ]
    #expect(RemoteHistory.claude(lines, project: "/p", hidden: []) == ["новый", "смотри a\nb\nc тут", "старый"])
    let codex = [line(["session_id": "S1", "text": "раз", "ts": 1]), line(["session_id": "s2", "text": "чужой", "ts": 2]),
                 line(["session_id": "s1", "text": "два", "ts": 3])]
    #expect(RemoteHistory.codex(codex, session: "s1") == ["два", "раз"])
    #expect(RemoteHistory.fit(Array(repeating: String(repeating: "x", count: 2000), count: 50)).count == 23)
}

/// История у проекта общая, а вкладку скрыли: ее запросы не приходят и через соседнюю.
@Test func remoteHistoryLeavesOutHiddenConversations() {
    let lines = [("открытый", "s1"), ("из скрытой", "s2"), ("из закрытой скрытой", "s3"), ("еще открытый", "s1")].map { text, session in
        Substring(#"{"display":"\#(text)","project":"/p","sessionId":"\#(session)"}"#)
    } + [#"{"display":"без номера","project":"/p"}"#]
    #expect(RemoteHistory.claude(lines, project: "/p", hidden: ["s2", "s3"]) == ["без номера", "еще открытый", "открытый"])
    #expect(RemoteHistory.claude(lines, project: "/p", hidden: []).count == 5)
}

@MainActor
@Test func remotePushGoesThroughTheRelayWhenItHasTheKey() throws {
    let rig = Rig()
    #expect(!rig.host.relayCanPush)
    rig.host.receive(Data([RelayFrame.ready, 0x01]))
    #expect(rig.host.relayCanPush)
    rig.frames.removeAll()
    let phones = [RemoteStore.Phone(id: "p1", pub: "", token_sha256: "", fcm: "tok-abc"),
                  RemoteStore.Phone(id: "p2", pub: "", token_sha256: "")]
    rig.host.pushViaRelay(RemotePushEvent(kind: "waiting"), to: phones)
    rig.host.pushViaRelay(RemotePushEvent(kind: "secret"), to: phones)
    #expect(rig.frames == [Data([RelayFrame.push, 2]) + Data("tok-abc".utf8)])
    // ретранслятор без PUSH_BOX: у телефона с ключом все равно push без текста
    let key = Data(repeating: 1, count: 32).b64u
    let keyed = [RemoteStore.Phone(id: "p3", pub: "", token_sha256: "", fcm: "tok-k", pushKey: key)]
    rig.frames.removeAll()
    rig.host.pushViaRelay(RemotePushEvent(kind: "done", tab: "t1", title: "Секрет"), to: keyed)
    #expect(rig.frames == [Data([RelayFrame.push, 3]) + Data("tok-k".utf8)])
    rig.host.disconnected()
    #expect(!rig.host.relayCanPush && !rig.host.relayCanPushBox)
    rig.host.receive(Data([RelayFrame.ready]))  // старый ретранслятор без флагов
    #expect(!rig.host.relayCanPush)
    rig.host.receive(Data([RelayFrame.ready, 0x03]))
    rig.frames.removeAll()
    rig.host.pushViaRelay(RemotePushEvent(kind: "done", tab: "t1", title: "Секрет"), to: keyed)
    let f = try #require(rig.frames.first)
    #expect(Array(f.prefix(4)) == [RelayFrame.pushBox, 3, 0, 5] && f.dropFirst(4).prefix(5) == Data("tok-k".utf8))
    let box = String(decoding: f.dropFirst(9), as: UTF8.self)
    #expect(!box.contains("Секрет"))
    #expect(RemotePushEvent.open(box, key: key, kind: "done")?["title"] as? String == "Секрет")
}

@Test func remotePushEventSealsForThePhoneOnly() throws {
    let key = Data(repeating: 9, count: 32).b64u
    let a = RemoteApproval(rid: "r1", sid: "11111111-2222-3333-4444-555555555555", tool: "Bash", text: "git push\n--force",
                           note: "Push", cut: false, warning: "", project: "app", title: "Релиз", agent: "", at: 1, tab: "t1")
    let tab = RemoteTab(id: "t1", title: "Релиз 1.70", project: "agentmeister", agent: "claude", status: "waiting",
                        direct: false, subscription: nil, exit: nil, strict: false, readOnly: false)
    let e = RemotePushEvent.approval(a, tab: tab)
    #expect(e.text == "Bash: git push" && e.title == "Релиз 1.70" && e.ask == "permission" && e.quietKey == "approval/r1")
    let box = try #require(e.sealed(key: key))
    let got = try #require(RemotePushEvent.open(box, key: key, kind: "approval"))
    #expect(got["tab"] as? String == "t1" && got["project"] as? String == "agentmeister" && got["ask"] as? String == "permission")
    #expect(got["rid"] as? String == "r1")
    // другой вид в aad или чужой ключ не открывают
    #expect(RemotePushEvent.open(box, key: key, kind: "done") == nil)
    #expect(RemotePushEvent.open(box, key: Data(repeating: 8, count: 32).b64u, kind: "approval") == nil)
    #expect(RemotePushEvent(kind: "done").sealed(key: nil) == nil)
    var q = a
    q.tool = "AskUserQuestion"
    q.text = #"[{"question":"Сколько попыток?","header":"","options":[],"multiSelect":false}]"#
    #expect(RemotePushEvent.approval(q, tab: nil).text == "Сколько попыток?")
    #expect(RemotePushEvent.clip(String(repeating: "я", count: 300), 200).count == 200)
}

@Test func remoteScreenKeepsSpacesAndJoinsSoftWraps() {
    func row(_ n: Int, _ cells: [(String, Int)], wrapped: Bool = false) -> TerminalContentRowSnapshot {
        TerminalContentRowSnapshot(absoluteRow: n, cells: cells.map { TerminalCellSnapshot(text: $0.0, width: $0.1, attribute: Attribute.empty) },
                                   isWrapped: wrapped)
    }
    // пустые ячейки между словами (так терминал хранит пробелы после курсора) и широкий символ с продолжением
    let rows = [row(0, [("a", 1), ("", 1), ("b", 1), ("", 1), ("", 1)]),
                row(1, [("界", 2), ("", 0), ("x", 1)]),
                row(2, [("c", 1), ("d", 1)], wrapped: true)]
    #expect(RemoteInput.screenLines(rows) == ["a b", "界xcd"])
}


@Test func remoteScreenCarriesColorsInUTF16() {
    typealias C = RemoteInput.Cell
    let row: [C] = [C(text: "⏺", color: "#3fb6a8"), C(text: " "), C(text: "B", flags: 1), C(text: "a", flags: 1), C(text: ""),
                    C(text: "😀", width: 2, color: "a2"), C(text: "", width: 0, color: "a2"), C(text: "x", color: "a2"),
                    C(text: " ", color: "a1"), C(text: "", color: "a1")]
    let s = RemoteInput.screen([row, [C(text: "y", color: "a2")]], wrapped: [false, true])
    #expect(s.lines == ["⏺ Ba 😀x  y"])
    // 😀 это две единицы UTF-16; перенесенная строка склеена, ее отрезок сдвинут
    #expect(s.runs[0] == [.init(start: 0, length: 1, color: "#3fb6a8", flags: 0), .init(start: 2, length: 2, color: nil, flags: 1),
                          .init(start: 5, length: 3, color: "a2", flags: 0), .init(start: 10, length: 1, color: "a2", flags: 0)])
}

@Test func remoteScreenCarriesFullWidthLineFills() {
    typealias C = RemoteInput.Cell
    // строка diff: фон у всех ячеек до края; обычная строка без фона; перенесенная терминалом строка берет фон своего последнего ряда
    let diff: [C] = [C(text: "+", bg: "#1f4a1f"), C(text: "x", bg: "#1f4a1f"), C(text: "", bg: "#1f4a1f")]
    let plain: [C] = [C(text: "o"), C(text: "k")]
    let wrapHead: [C] = [C(text: "a", bg: "a236"), C(text: "b", bg: "a236")]
    let wrapTail: [C] = [C(text: "c", bg: "a236"), C(text: "", bg: "a236")]
    let s = RemoteInput.screen([diff, plain, wrapHead, wrapTail], wrapped: [false, false, false, true])
    #expect(s.lines == ["+x", "ok", "abc"])
    #expect(s.fills == ["#1f4a1f", nil, "a236"])
    #expect(s.prefix(2).fills == ["#1f4a1f", nil])
    #expect(s.removing(0..<1).fills == [nil, "a236"])
}

@Test func remoteScreenFindsDialogAndSurveyChoices() {
    let rule = String(repeating: "─", count: 40)
    // диалог разрешения Claude Code на месте поля ввода
    let dialog = ["⏺ Bash(npm run build)", rule, " Bash command", "", "   npm run build", "   Build the app", "",
                  " Do you want to proceed?", " ❯ 1. Yes", "   2. Yes, and don't ask again for npm run commands in ~/app", "   3. No, and tell Claude what to do differently (esc)",
                  "", " Esc to cancel · Tab to amend"]
    let d = RemoteInput.dialogChoice(dialog)
    #expect(d?.kind == "dialog" && d?.title == "Bash command" && d?.question == "Do you want to proceed?")
    #expect(d?.options.map(\.key) == ["1", "2", "3"] && d?.options.first?.label == "Yes")
    // нумерованный список в ответе агента без черты диалога: не диалог
    #expect(RemoteInput.dialogChoice(["⏺ Варианты?", "  1. Да", "  2. Нет"]) == nil)
    // оценка сессии над полем ввода
    let survey = ["⏺ Готово", "", "● How is Claude doing this session? (optional)", "  1: Bad    2: Fine    3: Good    0: Dismiss"]
    let s = RemoteInput.surveyChoice(survey)
    #expect(s?.kind == "survey" && s?.question == "How is Claude doing this session? (optional)" && s?.options.map(\.key) == ["1", "2", "3", "0"])
    #expect(RemoteInput.surveyChoice(["⏺ Готово", "просто текст"]) == nil)
}

@Test func remoteSeesADialogInPlaceOfTheInput() {
    let rule = String(repeating: "─", count: 40)
    let dialog = ["⏺ Bash(npm run build)", rule, " Bash command", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"]
    #expect(RemoteInput.dialogOpen(dialog, agent: "claude", waiting: false))
    let input = ["⏺ Готово", "  1. Да", "  2. Нет", rule, "❯ ", rule, "  Opus 5.5"]
    // поле на месте: статус отстает от экрана, запрос пройдет
    #expect(!RemoteInput.dialogOpen(input, agent: "claude", waiting: false) && !RemoteInput.dialogOpen(input, agent: "claude", waiting: true))
    // вкладка запускается, поля еще нет
    #expect(!RemoteInput.dialogOpen(["claude"], agent: "claude", waiting: false))
    let codex = ["  Would you like to run the following command?", "  $ rm -rf build", "› 1. Yes, proceed (y)", "  2. No, and tell Codex what to do differently (esc)",
                 "  Press enter to confirm or esc to cancel"]
    #expect(RemoteInput.dialogOpen(codex, agent: "codex", waiting: false))
    #expect(!RemoteInput.dialogOpen(["• Done", "› 1. сначала тесты", "  2. потом сборка", "  gpt-5 · 80% left"], agent: "codex", waiting: false))
    #expect(RemoteInput.dialogOpen([], agent: "ori", waiting: true) && !RemoteInput.dialogOpen([], agent: "ori", waiting: false))
}

@MainActor
@Test func remotePromptIsRefusedWhileADialogIsOpen() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { tab.terminate() }
    workspace.tabs = [tab]
    let rule = String(repeating: "─", count: 40)
    tab.view.feed(text: [rule, " Bash command", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"].joined(separator: "\r\n"))
    #expect(workspace.dialogOpen(tab))
    #expect(workspace.remoteSend(tab.id.uuidString, text: "1 почини тесты", now: false) == .waiting)
    tab.view.feed(text: "\u{1b}[2J\u{1b}[H" + ["⏺ Готово", rule, "❯ ", rule, "  Opus 5.5"].joined(separator: "\r\n"))
    #expect(!workspace.dialogOpen(tab))
    #expect(workspace.remoteSend(tab.id.uuidString, text: "1 почини тесты", now: false) == nil)
}

@Test func remoteScreenWithoutTheInputDoesNotCrash() {
    // поля ввода на экране нет: вкладка только запустилась или на его месте диалог разрешения
    let rule = String(repeating: "─", count: 40)
    let dialog = ["⏺ Bash(npm run build)", rule, " Bash command", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"]
    for lines in [[], [""], ["❯ claude"], dialog] {
        let screen = RemoteScreen(lines: lines)
        let composer = RemoteInput.composerStart(lines, agent: "claude")
        #expect(composer == lines.count)
        #expect(RemoteInput.promptLine(lines, composer: composer) == nil)
        #expect(RemoteInput.suggestion(screen, composer: composer, agent: "claude") == nil)
        #expect(RemoteInput.draft(screen, composer: composer, agent: "claude") == nil)
    }
    // черта последней строкой
    #expect(RemoteInput.promptLine([rule], composer: 0) == nil)
}

@Test func remoteScreenDropsTheAgentComposer() {
    let rule = String(repeating: "─", count: 40)
    let claude = ["⏺ Готово", "", "✻ Brewed for 6m", "", rule, "❯ ", rule, "  Opus 5.5 · context 63%", "  ⏵⏵ auto mode on"]
    #expect(RemoteInput.composerStart(claude, agent: "claude") == 4)
    // диалог разрешения вместо поля ввода: экран не обрезается
    let dialog = ["⏺ Bash(rm -rf build)", rule, "Do you want to proceed?", "❯ 1. Yes", "  2. No"]
    #expect(RemoteInput.composerStart(dialog, agent: "claude") == dialog.count)
    #expect(RemoteInput.composerStart(["• Ran tests", "", "› Ask Codex", "", "  ⏎ send"], agent: "codex") == 2)
    #expect(RemoteInput.composerStart(claude, agent: "terminal") == claude.count)
    // во время /compact интерфейс стал ниже, под ним пустые строки терминала
    let compacting = ["❯ /compact", "", "· Compacting conversation… (41s)", "", rule, "❯", rule, "  Opus 5.5 · context 50%"]
        + Array(repeating: "", count: 20)
    #expect(RemoteInput.composerStart(compacting, agent: "claude") == 4)
    #expect(RemoteInput.composerStart(["• Ran tests", "", "› Ask Codex", "", "  ⏎ send"] + Array(repeating: " ", count: 12), agent: "codex") == 2)
}

@Test func remoteScreenTakesTheAgentSuggestion() {
    typealias R = RemoteScreen.Run
    let rule = String(repeating: "─", count: 40)
    func screen(_ prompt: String, _ runs: [R], next: [String] = [], nextRuns: [[R]] = []) -> RemoteScreen {
        RemoteScreen(lines: ["⏺ Готово", rule, prompt] + next + [rule, "  Opus 5.5"],
                     runs: [[], [], runs] + nextRuns + [[], []])
    }
    // курсор агента на первом знаке без цвета, остальное тусклое; продолжение на следующей строке тоже
    let dim = screen("❯ run the tests", [R(start: 3, length: 12, color: nil, flags: 2)],
                     next: ["  and commit"], nextRuns: [[R(start: 2, length: 10, color: nil, flags: 2)]])
    #expect(RemoteInput.suggestion(dim, composer: 1, agent: "claude") == "run the tests and commit")
    let grey = screen("❯ yes", [R(start: 3, length: 2, color: "#999999", flags: 0)])
    #expect(RemoteInput.suggestion(grey, composer: 1, agent: "claude") == "yes")
    // набранный текст цветом по умолчанию, пустое поле и заготовка "Try" подсказкой не считаются
    #expect(RemoteInput.suggestion(screen("❯ fix it", []), composer: 1, agent: "claude") == nil)
    #expect(RemoteInput.suggestion(screen("❯", []), composer: 1, agent: "claude") == nil)
    let tryHint = screen("❯ Try \"fix lint\"", [R(start: 3, length: 13, color: nil, flags: 2)])
    #expect(RemoteInput.suggestion(tryHint, composer: 1, agent: "claude") == nil)
    #expect(RemoteInput.suggestion(dim, composer: 1, agent: "codex") == nil)
    #expect(RemoteInput.gray("a244") && RemoteInput.gray("#8a8a8a") && !RemoteInput.gray("#3fb6a8") && !RemoteInput.gray("a2"))
}

/// Текст из поля ввода: перенос по ширине терминала убирается, набранный остается.
@Test func remoteDraftJoinsLinesWrappedByWidth() {
    let rule = String(repeating: "─", count: 40)
    func draft(_ field: [String], cols: Int? = 40) -> String? {
        var screen = RemoteScreen(lines: ["⏺ Готово", rule, "❯ " + field[0]] + field.dropFirst().map { $0.isEmpty ? "" : "  " + $0 } + [rule])
        screen.cols = cols
        return RemoteInput.draft(screen, composer: 1, agent: "claude")
    }
    #expect(draft(["проверь тесты вебхуков и перепиши", "обработчик ошибок"]) == "проверь тесты вебхуков и перепиши обработчик ошибок")
    #expect(draft(["проверь тесты", "потом собери"]) == "проверь тесты\nпотом собери")
    #expect(draft(["проверь тесты вебхуков и перепиши", "", "обработчик"]) == "проверь тесты вебхуков и перепиши\n\nобработчик")
    #expect(draft(["- проверь тесты вебхуков и весь код", "- собери"]) == "- проверь тесты вебхуков и весь код\n- собери")
    // адрес длиннее строки разрезан посередине
    let url = "https://example.com/" + String(repeating: "a", count: 40)
    #expect(draft([String(url.prefix(37)), String(url.dropFirst(37)), "посмотри"]) == url + "\nпосмотри")
    #expect(draft(["проверь тесты вебхуков и перепиши", "обработчик ошибок"], cols: nil) == "проверь тесты вебхуков и перепиши\nобработчик ошибок")
}

@Test func remoteScreenFindsATallComposerAndItsDraft() {
    typealias R = RemoteScreen.Run
    let rule = String(repeating: "─", count: 40)
    // Chat in main session вставил заметку в поле ввода: поле в два десятка строк, под ним строка состояния
    let note = (1...22).map { "  > строка заметки \($0)" }
    let status = ["  Opus 5.5 high · proxy main GE · context 85%", "  week 46%", "  main · memory 13.0/16 GB", "  session file 142 MB", "  ⏵⏵ auto mode on"]
    let lines = ["⏺ Готово", "", rule, "❯ Here is a note offered by a side agent:"] + note + [rule] + status
    #expect(RemoteInput.composerStart(lines, agent: "claude") == 2)
    let screen = RemoteScreen(lines: lines)
    #expect(RemoteInput.draft(screen, composer: 2, agent: "claude") == (["Here is a note offered by a side agent:"] + note.map { String($0.dropFirst(2)) }).joined(separator: "\n"))
    // пустое поле, подсказка и заготовка "Try" черновиком не считаются
    let empty = RemoteScreen(lines: ["⏺ Готово", rule, "❯", rule, "  Opus 5.5"])
    #expect(RemoteInput.draft(empty, composer: 1, agent: "claude") == nil)
    let dim = RemoteScreen(lines: ["⏺ Готово", rule, "❯ run the tests", rule, "  Opus 5.5"],
                           runs: [[], [], [R(start: 3, length: 12, color: nil, flags: 2)], [], []])
    #expect(RemoteInput.draft(dim, composer: 1, agent: "claude") == nil)
    #expect(RemoteInput.draft(RemoteScreen(lines: ["⏺ Готово", rule, "❯ fix it", rule]), composer: 1, agent: "claude") == "fix it")
    // "❯" и черта сверху есть, а черты снизу нет (диалог или старый текст): это не поле ввода
    #expect(RemoteInput.composerStart(["⏺ a", rule, "❯ 1. Yes", "  2. No"], agent: "claude") == 4)
}

@Test func remoteMeterTakesTheFresherClaudeLimits() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("meter-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent("promptsill"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let now = Date(timeIntervalSince1970: 1_797_150_000)
    let config = dir.appendingPathComponent("claude.json")
    // /usage из ~/.claude.json: пять часов уже сбросились, неделя еще идет
    try Data(#"{"cachedUsageUtilization":{"fetchedAtMs":1797100000000,"utilization":{"five_hour":{"utilization":24,"resets_at":"2026-12-10T12:59:59.909211+00:00"},"seven_day":{"utilization":35,"resets_at":"2026-12-17T15:59:59.909232+00:00"}}}}"#.utf8).write(to: config)
    var limits = RemoteMeter.claudeLimits(cache: dir.path, claudeConfig: config.path, now: now)
    // сбросившиеся пять часов не пропадают, а стоят пустыми без времени сброса
    #expect(limits == [.init(kind: "five_hour", used: 0, resets: 0), .init(kind: "seven_day", used: 35, resets: 1_797_523_199)])
    // строка состояния новее: берем ее
    try Data(#"{"five_hour":{"used_percentage":16,"resets_at":1797160800},"seven_day":{"used_percentage":40,"resets_at":1797440400},"updated_at":1797149000}"#.utf8)
        .write(to: dir.appendingPathComponent("promptsill/limits.json"))
    limits = RemoteMeter.claudeLimits(cache: dir.path, claudeConfig: config.path, now: now)
    #expect(limits == [.init(kind: "five_hour", used: 16, resets: 1_797_160_800), .init(kind: "seven_day", used: 40, resets: 1_797_440_400)])
    let meter = RemoteMeter(context: .init(used: 497_000, size: 1_000_000), limits: limits)
    let json = meter.json
    #expect((json["context"] as? [String: Any])?["size"] as? Int == 1_000_000)
    #expect((json["limits"] as? [[String: Any]])?.first?["resets"] as? Int == 1_797_160_800)
    // после сброса Claude Code присылает только неделю: пять часов берутся из /usage, там они уже сбросились
    try Data(#"{"seven_day":{"used_percentage":59,"resets_at":1797523200},"updated_at":1797149000}"#.utf8)
        .write(to: dir.appendingPathComponent("promptsill/limits.json"))
    limits = RemoteMeter.claudeLimits(cache: dir.path, claudeConfig: config.path, now: now)
    #expect(limits == [.init(kind: "five_hour", used: 0, resets: 0), .init(kind: "seven_day", used: 59, resets: 1_797_523_200)])
}

@Test func remoteMeterReadsCodexWindowsByLength() {
    let now = Date(timeIntervalSince1970: 1_797_150_000)
    let rate: [String: Any] = ["limit_id": "codex",
                               "primary": ["used_percent": 1.0, "window_minutes": 10080, "resets_at": 1_797_494_936],
                               "secondary": ["used_percent": 12.5, "window_minutes": 300, "resets_at": 1_797_151_000]]
    #expect(RemoteMeter.codexWindows(rate, now: now) == [.init(kind: "five_hour", used: 12.5, resets: 1_797_151_000),
                                                         .init(kind: "seven_day", used: 1, resets: 1_797_494_936)])
    #expect(RemoteMeter.isoDate("2026-12-10T12:59:59.909211+00:00")?.timeIntervalSince1970 == 1_796_907_599)
}

/// Файлы в ~/.cache может писать сессия: число, которого не бывает, считается отсутствующим и приложение не роняет.
@Test func hugeNumbersInCachesAreIgnored() throws {
    let now = Date(timeIntervalSince1970: 1_797_150_000)
    for bad in [1e300, -1e300, 9.3e18, .infinity, .nan] {
        #expect(RemoteMeter.parse(["five_hour": ["used_percentage": 12, "resets_at": bad]], now: now) == [.init(kind: "five_hour", used: 12, resets: 0)])
        let e = HeadsUpData.Entry(ts: bad, headline: "x", project: nil, cwd: nil, session: nil, tag: nil, times: nil, detail: nil, read: nil)
        #expect(RemoteNote.from(e, tab: nil).at == 0)
    }
    // время заметки дробное, секунды остаются
    let line = #"{"ts": 1797145727.913, "headline": "x"}"#
    #expect(RemoteNote.from(try JSONDecoder().decode(HeadsUpData.Entry.self, from: Data(line.utf8)), tab: nil).at == 1_797_145_727)
}

@Test func remoteScreenFindsTheClaudeDialogTop() {
    let rule = String(repeating: "─", count: 40)
    let permission = ["⏺ Готово", "", "⏺ Bash(rm -rf build)", "", rule, " Bash command", "   rm -rf build", "", " Do you want to proceed?",
                      " ❯ 1. Yes", "   2. No", "", " Esc to cancel", "", ""]
    #expect(RemoteInput.dialogStart(permission) == 4)
    // план с чертами внутри: режем по верхней
    let plan = ["⏺ План готов", "", rule, " Ready to code?", "", " Here is Claude's plan:", rule, " 1. Шаг", rule, " ❯ 1. Yes", "   2. No"]
    #expect(RemoteInput.dialogStart(plan) == 2)
    #expect(RemoteInput.dialogStart(["⏺ Готово", "", "просто текст"]) == nil)
}

@Test func remoteIconIsASmallSquarePng() throws {
    let image = NSImage(size: NSSize(width: 300, height: 200), flipped: false) { r in
        NSColor.systemTeal.setFill(); r.fill(); return true
    }
    let png = try #require(RemoteIcons.png(image))
    let rep = try #require(NSBitmapImageRep(data: png))
    #expect(rep.pixelsWide == 96 && rep.pixelsHigh == 96)
    #expect(png.count <= 40_000)
}

@Test func remoteTabAlwaysSaysWhetherItStaysAwake() {
    // телефон прячет «Не спать», если поля нет: так он узнает старый Mac
    #expect(RemoteTab(id: "a", title: "t", project: "p", agent: "claude", status: "idle", direct: false, subscription: nil, exit: nil, strict: false, readOnly: false).json["awake"] as? Bool == false)
    #expect(RemoteTab(id: "a", title: "t", project: "p", agent: "claude", status: "idle", direct: false, subscription: nil, exit: nil, strict: false, readOnly: false, awake: true).json["awake"] as? Bool == true)
}

@Test func remoteProjectCarriesItsIconOnlyWhenThereIsOne() {
    #expect(RemoteProject(id: "a", name: "ledger", icon: "f00d").json["icon"] as? String == "f00d")
    #expect(RemoteProject(id: "a", name: "ledger").json["icon"] == nil)
}

@MainActor @Test func remoteIconForHomeIsTheHouse() throws {
    // домашняя папка: тот же домик, что на Mac, а не пустая иконка
    let id = try #require(RemoteIcons.id(forProject: NSHomeDirectory()))
    let png = try #require(RemoteIcons.png(id: id))
    let rep = try #require(NSBitmapImageRep(data: png))
    #expect(rep.pixelsWide == 96 && rep.pixelsHigh == 96)
    #expect(RemoteIcons.id(forProject: NSHomeDirectory()) == id)
}

@Test func remoteNotesFitDropsOldDetailsFirst() {
    let long = String(repeating: "п", count: 3000)
    let notes = (0..<30).map { i in
        RemoteNote(id: "n\(i)", tag: "Heads up", headline: "заметка \(i)", project: "p", tab: nil, at: 100 - i, detail: long, read: false, times: 1)
    }
    let fit = RemoteNote.fit(notes, limit: 20_000)
    #expect(fit.count == 30)
    #expect(fit.first?.detail != nil)
    #expect(fit.last?.detail == nil)
    #expect(RemoteNote.fit(notes, limit: 2_000).count < 30)
    #expect(RemoteNote.id(1.5, "a") == RemoteNote.id(1.5, "a") && RemoteNote.id(1.5, "a") != RemoteNote.id(1.5, "b"))
}

@Test func remoteScreenKnowsTheRowOfEachLine() {
    let a = RemoteInput.Cell(text: "a")
    let s = RemoteInput.screen([[a], [a], [a], [a]], wrapped: [false, true, false, true])
    #expect(s.lines == ["aa", "aa"] && s.rows == [0, 2])
    #expect(s.prefix(1).rows == [0])
}

@Test func remoteScreenCutsTheHeadsUpCard() throws {
    let rule = String(repeating: "─", count: 40)
    let lines = ["⏺ Готово", "", "✻ Ideating… (7m 16s)", "  ⎿  Tip: Use /btw", "", "[-]",
                 "✦ Heads up · Пока ты читаешь историю сессии на телефоне, он каждые полторы секунды",
                 "  мобильный трафик.", "  1: Learn more   2: Knew this already   0: Dismiss", "", rule, "❯", rule]
    let found = try #require(RemoteInput.noteCard(Array(lines.prefix(10))))
    #expect(found.range == 5..<9 && found.card.tag == "Heads up")
    #expect(found.card.headline == "Пока ты читаешь историю сессии на телефоне, он каждые полторы секунды мобильный трафик.")
    #expect(found.card.options.map(\.key) == ["1", "2", "0"] && found.card.options[1].label == "Knew this already")
    let left = RemoteScreen(lines: Array(lines.prefix(10))).removing(found.range).lines
    #expect(left == ["⏺ Готово", "", "✻ Ideating… (7m 16s)", "  ⎿  Tip: Use /btw", "", ""])
    #expect(RemoteInput.noteCard(["✦ Готово, но не заметка"]) == nil)
    #expect(RemoteInput.keys["0"] == "0")
    // раскрытая после Learn more: пояснение и другие кнопки
    let open = ["[-]", "✦ Heads up · Кнопки шлют голые цифры.", "", "  Кнопки карточки могут нажать не туда",
                "  - Телефон узнает о карточке из снимка", "", "  1: Understood   2: Chat in main session   3: I knew this", ""]
    let wide = try #require(RemoteInput.noteCard(open))
    #expect(wide.range == 0..<7)
    #expect(wide.card.headline == "Кнопки шлют голые цифры.")
    #expect(wide.card.detail == "Кнопки карточки могут нажать не туда\n- Телефон узнает о карточке из снимка")
    #expect(wide.card.options.map(\.label) == ["Understood", "Chat in main session", "I knew this"])
    #expect(RemoteCard.same("a  b\nc", "a b c"))
}

@Test func remoteScreenCutsTheHeadsUpCardWithoutTheMark() throws {
    // Claude Code 2.1.345: значка ✦ перед тегом нет, [-] справа
    let lines = ["⏺ Готово", "", "✻ Simmering… (1m 42s)", "  ⎿  Tip: Use /btw", String(repeating: " ", count: 60) + "[-]",
                 "  Heads up · Claude Code сжимает длинные сессии и во время простоя, поэтому одна команда может не сохранить их историю",
                 "  целиком.", "  1: Learn more   2: Knew this already   0: Dismiss", ""]
    let found = try #require(RemoteInput.noteCard(lines))
    #expect(found.range == 4..<8 && found.card.tag == "Heads up")
    #expect(found.card.headline.hasPrefix("Claude Code сжимает") && found.card.headline.hasSuffix("историю целиком."))
    #expect(found.card.options.map(\.key) == ["1", "2", "0"])
    // запрос в очереди под карточкой ей не мешает
    #expect(RemoteInput.noteCard(lines + ["  ❯ потом запусти тесты"])?.card == found.card)
    // без кнопок или в ответе агента это просто текст
    #expect(RemoteInput.noteCard(["⏺ Итог", "  Heads up · так начинается заметка", ""]) == nil)
    #expect(RemoteInput.noteCard(["  Heads up · пример", "  1: Learn more   0: Dismiss", "", "✻ Crunched for 3s"]) == nil)
}

@Test func remoteScreenCutsTheCardBelowItsQuoteInTheQueue() throws {
    // Discuss на телефоне поставил цитату заметки в очередь, а карточка с кнопками еще на экране
    let lines = ["❯ Here is a note offered by a side agent:", "", "  > Heads up · Поиск по перепискам другого Mac пропускает скрытые вкладки.",
                 "  ⎿  Queued · ctrl+enter to send now", "", "✢ Coalescing… (32m 27s · ↓ 63.8k tokens)",
                 "  ⎿  Tip: Use /btw to ask a side question without interrupting Claude", String(repeating: " ", count: 60) + "[-]",
                 "  Heads up · Поиск по перепискам другого Mac пропускает скрытые вкладки.",
                 "  1: Learn more   2: Knew this already   0: Dismiss", ""]
    let found = try #require(RemoteInput.noteCard(lines))
    #expect(found.range == 7..<10 && found.card.headline == "Поиск по перепискам другого Mac пропускает скрытые вкладки.")
    let left = RemoteScreen(lines: lines).removing(found.range).lines
    #expect(left == Array(lines.prefix(7)) + [""])
    // карточку закрыли, осталась только цитата: карточки нет
    #expect(RemoteInput.noteCard(left) == nil)
}

@Test func remoteScreenAsksWhyTheNoteWasDismissed() throws {
    let row = "  Dismissed.   1: That was helpful   2: Not relevant   3: Couldn’t understand   4: Turn off suggestions   0: Dismiss"
    let c = try #require(RemoteInput.noteFeedback(["✻ Crunched for 28m 9s · done 11:02 AM", "", row, ""]))
    #expect(c.kind == "survey" && c.question == "Dismissed.")
    #expect(c.options.map(\.key) == ["1", "2", "3", "4", "0"] && c.options[2].label == "Couldn’t understand")
    #expect(c.options.allSatisfy { RemoteInput.keys[$0.key] != nil })
    // узкое окно: варианты на двух строках
    let narrow = RemoteInput.noteFeedback(["  Dismissed.   1: That was helpful   2: Not relevant", "  4: Turn off suggestions   0: Dismiss"])
    #expect(narrow?.options.map(\.key) == ["1", "2", "4", "0"])
    #expect(RemoteInput.noteFeedback(["⏺ Готово", "  порты   1: занят   2: свободен"]) == nil)
    #expect(RemoteInput.noteFeedback([row, "", "⏺ Дальше"]) == nil)
}

@Test func remoteCommandsReadClaudeCommandsAndSkills() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cmds-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fm = FileManager.default
    try fm.createDirectory(atPath: root + "/home/commands/front", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: root + "/home/skills/release", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: root + "/home/skills/hidden", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: root + "/proj/.claude/commands", withIntermediateDirectories: true)
    try "---\nname: where\ndescription: \"Where we left off\"\n---\nbody".write(toFile: root + "/home/commands/where.md", atomically: true, encoding: .utf8)
    try "---\ndescription: Test the front\n---\n".write(toFile: root + "/home/commands/front/test.md", atomically: true, encoding: .utf8)
    try "---\nname: release\ndescription: Ship it\n---\n".write(toFile: root + "/home/skills/release/SKILL.md", atomically: true, encoding: .utf8)
    try "---\nname: hidden\nuser-invocable: false\n---\n".write(toFile: root + "/home/skills/hidden/SKILL.md", atomically: true, encoding: .utf8)
    try "---\ndescription: Project version\n---\n".write(toFile: root + "/proj/.claude/commands/where.md", atomically: true, encoding: .utf8)
    let list = RemoteCommands.claude(project: root + "/proj", claudeHome: root + "/home")
    let custom = list.filter { $0.source != "builtin" }
    // команда проекта закрывает одноименную пользовательскую, скилл со скрытым вызовом пропущен
    #expect(custom.map(\.name) == ["where", "front:test", "release"])
    #expect(custom.first?.description == "Project version" && custom.first?.source == "project")
    #expect(list.first?.name == "compact")
    #expect(list.contains { $0.name == "rate-limit-options" && $0.source == "builtin" })
    #expect(Set(list.map(\.name)).count == list.count)
}

@Test func remoteCommandsReadPluginsAndAccountSkills() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("plug-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    func write(_ path: String, _ text: String) throws {
        let dir = (root + path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try text.write(toFile: root + path, atomically: true, encoding: .utf8)
    }
    let skill = "---\ndescription: Does it\n---\n"
    for plugin in ["on", "off", "other"] { try write("/cache/\(plugin)/skills/go/SKILL.md", skill) }
    try write("/cache/on/commands/run.md", skill)
    try write("/home/skills/synced/account/docx/SKILL.md", skill)
    try write("/home/settings.json", #"{"enabledPlugins":{"on@m":true,"off@m":true,"other@m":true}}"#)
    try write("/proj/.claude/settings.json", #"{"enabledPlugins":{"off@m":false}}"#)
    try write("/home/plugins/installed_plugins.json", """
    {"version":2,"plugins":{"on@m":[{"scope":"user","installPath":"\(root)/cache/on"}],"off@m":[{"scope":"user","installPath":"\(root)/cache/off"}],
    "other@m":[{"scope":"project","projectPath":"/elsewhere","installPath":"\(root)/cache/other"}]}}
    """)
    let list = RemoteCommands.claude(project: root + "/proj", claudeHome: root + "/home").filter { $0.source != "builtin" }
    #expect(list.map(\.name) == ["docx", "on:run", "on:go"])
}

@Test func remoteCommandsFitOneMessageWithoutLosingCommands() throws {
    let many = (0..<300).map { RemoteCommand(name: "skill-\($0)", description: String(repeating: "\"я", count: 70), source: "user") }
    let fit = RemoteCommands.fit(many)
    #expect(fit.map(\.name) == many.map(\.name))
    #expect(try JSONSerialization.data(withJSONObject: fit.map(\.json)).count < 60_000)
    #expect(RemoteCommands.fit(Array(many.prefix(5))) == Array(many.prefix(5)))
}

@Test func remoteScreenDropsAClaudeComposerWithTheSessionNameInItsRule() {
    let rule = String(repeating: "─", count: 40)
    // как на телефоне: имя сессии в верхней черте, хвост черты перенесен отдельной строкой, выше старые черты
    let lines = ["✳ Imagining… (1m 41s)", "  ⎿  Tip: Use /btw", "", rule, rule, rule + " recipes-fixes", "─", "❯ ", rule,
                 "  Opus 5.5 high · recipes-fixes", "  ▶▶ auto mode on"]
    #expect(RemoteInput.composerStart(lines, agent: "claude") == 3)
    var labeled = ["⏺ Готово", rule + " fixes ─", "❯ draft text", rule, "  Opus 5.5"]
    #expect(RemoteInput.composerStart(labeled, agent: "claude") == 1)
    labeled[2] = "❯ "
    #expect(RemoteInput.promptLine(lines, composer: 5) == 7)
}

@Test func remoteScreenDropsTheOriComposerAndFooter() {
    let rule = String(repeating: "─", count: 40)
    // как на телефоне во время хода: подсказка в поле на две строки и строка состояния в три
    let ori = ["  └ ✓ shell find Assets -name \"*.prefab\"", "", ":. Working…", rule,
               "❯ Enter to steer · Tab to queue follow-up · Esc", "  to interrupt", rule,
               " nemotron-3-ultra-550b-a55b:free · high · running", " │ recipes-fixes", " 62k/1M (6%) · $0.00 · online"]
    #expect(RemoteInput.composerStart(ori, agent: "ori") == 3)
}

@Test func remoteCommandsReadOriSkills() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("ori-cmds-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let fm = FileManager.default
    for dir in ["/home/.agents/skills/release", "/home/.claude/skills/where", "/proj/.ori/skills/release"] {
        try fm.createDirectory(atPath: root + dir, withIntermediateDirectories: true)
    }
    try "---\nname: release\ndescription: Ship it\n---\n".write(toFile: root + "/home/.agents/skills/release/SKILL.md", atomically: true, encoding: .utf8)
    try "---\nname: where\ndescription: Where we left off\n---\n".write(toFile: root + "/home/.claude/skills/where/SKILL.md", atomically: true, encoding: .utf8)
    try "---\nname: release\ndescription: Project release\n---\n".write(toFile: root + "/proj/.ori/skills/release/SKILL.md", atomically: true, encoding: .utf8)
    let list = RemoteCommands.ori(project: root + "/proj", home: root + "/home")
    let custom = list.filter { $0.source != "builtin" }
    // скилл проекта закрывает одноименный пользовательский
    #expect(custom.map(\.name) == ["release", "where"])
    #expect(custom.first?.description == "Project release")
    #expect(list.contains { $0.name == "effort" && $0.source == "builtin" })
}

@Test func remoteScreenKeepsTheTerminalWidthWhenCut() {
    var screen = RemoteScreen(lines: ["a", "b", "c"])
    screen.cols = 120
    #expect(screen.prefix(2).cols == 120)
    #expect(screen.removing(0..<1).cols == 120)
}

@MainActor
@Test func remotePhoneChangesItsKeyWithoutPairingAgain() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    var renewed = Phone()
    #expect(try ask(["t": "rekey", "id": 1, "pub": "AAAA"])["error"] as? String == "bad-request")
    #expect(try ask(["t": "rekey", "id": 2, "pub": Data(repeating: 4, count: 65).b64u])["error"] as? String == "bad-request")
    #expect(try ask(["t": "rekey", "id": 3, "pub": renewed.key.publicKey.b64u])["t"] as? String == "ok")
    #expect(rig.saved.last?.first?.next == renewed.key.publicKey.b64u)
    #expect(rig.saved.last?.first?.pub == phone.key.publicKey.b64u)

    // до входа новым ключом старый еще работает
    rig.t = rig.t.addingTimeInterval(1)
    rig.open(2)
    rig.data(2, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    #expect(!rig.closed(2))

    // вошел новым: он основной, старый больше не принимается
    rig.t = rig.t.addingTimeInterval(1)
    rig.open(3)
    rig.data(3, try renewed.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try renewed.finish(try #require(rig.lastData(3)))
    #expect(rig.saved.last?.first?.pub == renewed.key.publicKey.b64u && rig.saved.last?.first?.next == nil)
    rig.t = rig.t.addingTimeInterval(1)
    rig.open(4)
    rig.data(4, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    #expect(rig.closed(4))
}

@Test func pushTextIsTheAgentsLastReply() {
    let claude = Data(###"{"type":"assistant","message":{"content":[{"type":"text","text":"## Готово\n**8 тестов** проходят."}]}}"###.utf8)
    #expect(SessionContext.claudeReply(claude) == "## Готово\n**8 тестов** проходят.")
    // сообщение только с вызовом инструмента не ответ
    #expect(SessionContext.claudeReply(Data(#"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash"}]}}"#.utf8)) == nil)
    let codex = Data(#"{"type":"event_msg","payload":{"type":"agent_message","message":"Done, tests pass"}}"#.utf8)
    #expect(SessionContext.codexReply(codex) == "Done, tests pass")
    #expect(RemotePushEvent.clipMarkdown("## Готово\n**8 тестов** проходят.") == "Готово 8 тестов проходят.")
    let tab = RemoteTab(id: "t1", title: "Тесты", project: "app", agent: "claude", status: "idle", direct: false, subscription: nil,
                        exit: nil, strict: false, readOnly: false)
    let long = String(repeating: "а", count: 900)
    #expect(RemotePushEvent.status("done", tab: tab, reply: long).json["text"] as? String == String(repeating: "а", count: 499) + "…")
}

@MainActor
private final class FakeWebStream: RemoteWebStream {
    var sent: [Data] = []
    var closed = false
    var onData: (Data) -> Void = { _ in }
    var onClose: () -> Void = {}
    var paused = false
    func send(_ data: Data, sent done: @escaping @MainActor () -> Void) {
        sent.append(data)
        done()
    }
    func pause(_ on: Bool) { paused = on }
    func close() { closed = true }
}

@MainActor
private final class FakeWeb: RemoteWebSource {
    var on = true
    var streams: [FakeWebStream] = []
    var vias: [String?] = []
    /// mihomo поднимается: ответ ждет здесь.
    var slow = false
    var late: (() -> Void)?
    func webRoute(via: String?, done: @escaping @MainActor (Result<RemoteWebRoute, RemoteRefusal>) -> Void) {
        if slow { late = { done(self.webRoute(via: via)) } } else { done(webRoute(via: via)) }
    }
    func webRoute(via: String?) -> Result<RemoteWebRoute, RemoteRefusal> {
        vias.append(via)
        return on ? .success(RemoteWebRoute(port: 7890, zone: "Asia/Almaty", language: "en-US", exit: "KZ")) : .failure(.webOff)
    }
    func connect(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) -> RemoteWebStream {
        let s = FakeWebStream()
        s.onData = onData
        s.onClose = onClose
        streams.append(s)
        return s
    }
}

@MainActor
@Test func remoteBrowserStreamsBytesToTheProxyPort() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let web = FakeWeb()
    rig.host.web = web
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    let opened = try ask(["t": "web-open", "id": 1, "via": "main"])
    #expect(opened["t"] as? String == "web" && opened["sid"] as? Int == 1 && opened["zone"] as? String == "Asia/Almaty" && opened["exit"] as? String == "KZ")
    #expect(web.vias == ["main"])
    // байты телефона идут в поток без ответа, ответ mihomo приходит событием
    let before = rig.frames.count
    rig.data(1, try phone.seal(["t": "web-data", "sid": 1, "data": Data("CONNECT claude.ai:443 HTTP/1.1\r\n\r\n".utf8).base64EncodedString()]))
    #expect(rig.frames.count == before)
    #expect(web.streams[0].sent == [Data("CONNECT claude.ai:443 HTTP/1.1\r\n\r\n".utf8)])
    web.streams[0].onData(Data("HTTP/1.1 200 OK\r\n\r\n".utf8))
    let event = try phone.open(try #require(rig.lastData(1)))
    #expect(event["t"] as? String == "web-data" && event["sid"] as? Int == 1)
    #expect(Data(base64Encoded: event["data"] as! String) == Data("HTTP/1.1 200 OK\r\n\r\n".utf8))
    web.streams[0].onClose()
    #expect(try phone.open(try #require(rig.lastData(1)))["t"] as? String == "web-closed")
    // выключенный браузер отказывает, закрытие телефоном закрывает поток
    _ = try ask(["t": "web-open", "id": 2])
    rig.data(1, try phone.seal(["t": "web-close", "sid": 2]))
    #expect(web.streams[1].closed)
    // mihomo еще поднимается: ответ приходит позже, а ушедшему телефону поток не открывается
    web.slow = true
    let silent = rig.frames.count
    rig.data(1, try phone.seal(["t": "web-open", "id": 7]))
    #expect(rig.frames.count == silent)
    web.late?()
    let slow = try phone.open(try #require(rig.lastData(1)))
    #expect(slow["id"] as? Int == 7 && slow["sid"] as? Int == 3 && web.streams.count == 3)
    web.slow = false
    web.on = false
    #expect(try ask(["t": "web-open", "id": 3])["error"] as? String == "web-off")
    // ретранслятор отключился: потоки закрыты вместе с каналами
    rig.host.disconnected()
    #expect(web.streams[2].closed)
}

/// Большая загрузка не копится в памяти: Mac читает у mihomo, только пока телефон подтверждает принятое.
@MainActor
@Test func browserStreamWaitsForTheSlowSide() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let web = FakeWeb()
    rig.host.web = web
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    rig.data(1, try phone.seal(["t": "web-open", "id": 1, "window": 100_000]))
    let opened = try phone.open(try #require(rig.lastData(1)))
    #expect(opened["window"] as? Int == RemoteHost.webWindow)
    // кусок mihomo не больше 24 КБ: в base64 он помещается в одно сообщение Noise
    let chunk = Data(count: 24_000)
    for _ in 0..<4 { web.streams[0].onData(chunk) }
    #expect(!web.streams[0].paused)
    web.streams[0].onData(chunk)
    #expect(web.streams[0].paused)
    rig.data(1, try phone.seal(["t": "web-ack", "sid": 1, "bytes": 24_000]))
    #expect(!web.streams[0].paused)
    // сокет Mac забит: ждут все потоки, и старого телефона без окна тоже
    rig.data(1, try phone.seal(["t": "web-open", "id": 2]))
    rig.host.holdWeb(true)
    #expect(web.streams.map(\.paused) == [true, true])
    rig.host.holdWeb(false)
    #expect(web.streams.map(\.paused) == [false, false])
    for _ in 0..<40 { web.streams[1].onData(chunk) }
    #expect(!web.streams[1].paused)
    // байты телефона ушли в mihomo: подтверждаем только тому, кто прислал окно
    let before = rig.frames.count
    rig.data(1, try phone.seal(["t": "web-data", "sid": 2, "data": chunk.base64EncodedString().prefix(4000).description]))
    let afterOld = rig.frames.count
    #expect(afterOld == before)
    // и не по кадру, а набрав 64 КБ: мелкие куски https иначе забивали бы очередь телефона подтверждениями
    let part = Data(count: 24 * 1024)
    for _ in 0..<2 { rig.data(1, try phone.seal(["t": "web-data", "sid": 1, "data": part.base64EncodedString()])) }
    let early = rig.frames.count
    #expect(early == before)
    rig.data(1, try phone.seal(["t": "web-data", "sid": 1, "data": part.base64EncodedString()]))
    let afterNew = rig.frames.count
    #expect(afterNew == before + 1)
}

/// Телефон на медленной связи: кадры ждут в очереди, как у ретранслятора, пока он их не прочтет.
@MainActor
private final class SlowPhone {
    let rig: Rig
    var phone = Phone()
    let web = FakeWeb()
    private var seen = 0
    /// Не прочитанное телефоном: на 65-м ретранслятор закрыл бы канал.
    private(set) var waiting: [[String: Any]] = []
    var got: [Int: Int] = [:]
    var closed: Set<Int> = []

    init() throws {
        rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
        rig.host.web = web
        rig.open(1)
        rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
        try phone.finish(try #require(rig.lastData(1)))
        seen = rig.frames.count
    }

    func say(_ obj: [String: Any]) throws {
        rig.data(1, try phone.seal(obj))
        try pull()
    }

    func pull() throws {
        while seen < rig.frames.count {
            waiting.append(try phone.open(Data(rig.frames[seen].dropFirst(5))))
            seen += 1
        }
    }

    func open(_ id: Int) throws {
        try say(["t": "web-open", "id": id, "window": 512 * 1024])
    }

    /// Прочесть n кадров. Потоки из [stuck] страница не читает: байты дошли, но подтверждения нет.
    func read(_ n: Int, stuck: Set<Int> = []) throws {
        for _ in 0..<min(n, waiting.count) {
            let m = waiting.removeFirst(), sid = m["sid"] as? Int ?? 0
            switch m["t"] as? String {
            case "web": try say(["t": "web-data", "sid": sid, "data": Data("GET /".utf8).base64EncodedString()])
            case "web-data":
                let bytes = Data(base64Encoded: m["data"] as! String)!.count
                got[sid, default: 0] += bytes
                if !stuck.contains(sid), !closed.contains(sid) { try say(["t": "web-ack", "sid": sid, "bytes": bytes]) }
            case "web-closed": closed.insert(sid)
            default: break
            }
        }
    }

    /// mihomo отдает потокам все, что они готовы прочесть.
    func serve(_ streams: some Sequence<FakeWebStream>, _ bytes: Int = 24 * 1024) throws {
        var more = true
        while more {
            more = false
            for s in streams where !s.paused && !s.closed {
                s.onData(Data(count: bytes))
                more = true
            }
        }
        try pull()
    }
}

/// Шесть загрузок сразу на медленной связи: в пути меньше 40 кадров на весь канал, и ретранслятор его не закрывает.
@MainActor
@Test func heavyPageDoesNotOverfillThePhoneQueue() throws {
    let p = try SlowPhone()
    for id in 1...6 { try p.open(id) }
    try p.read(6)
    #expect(p.waiting.isEmpty)
    var most = 0
    for _ in 0..<60 {
        try p.serve(p.web.streams)
        most = max(most, p.waiting.count)
        #expect(p.waiting.count < 40)  // при 24 КБ в кадре это меньше мегабайта
        try p.read(7)
    }
    #expect(most > 30)
    // места хватает всем поровну
    #expect(p.got.count == 6 && p.got.values.min() ?? 0 > (p.got.values.max() ?? 0) / 2)
    // много соединений с мелкими ответами упираются в тот же предел
    let q = try SlowPhone()
    for id in 1...48 { try q.open(id) }
    try q.read(48)
    try q.serve(q.web.streams, 100)
    #expect(q.waiting.count == RemoteWebLine.maxFrames + RemoteWebLine.probes)
}

/// Поток, который страница не читает, и закрытые потоки место в канале навсегда не занимают.
@MainActor
@Test func stuckAndClosedStreamsDoNotBlockTheOthers() throws {
    let p = try SlowPhone()
    for id in 1...4 { try p.open(id) }
    try p.read(4)
    // два видео на паузе заняли весь канал: дальше их кадры дошли, а подтвердить их некому
    let stuck: Set<Int> = [1, 2]
    for _ in 0..<20 {
        try p.serve(p.web.streams.prefix(2))
        try p.read(100, stuck: stuck)
        try p.serve(p.web.streams.dropFirst(2))
        try p.read(100, stuck: stuck)
    }
    #expect(p.got[3, default: 0] > 2 << 20 && p.got[4, default: 0] > 2 << 20)

    // телефон закрыл потоки, байты которых еще в пути: подтверждений о них не будет
    let q = try SlowPhone()
    for id in 1...3 { try q.open(id) }
    try q.read(3)
    try q.serve(q.web.streams.prefix(2))
    #expect(q.waiting.count > 30)
    for sid in 1...2 {
        q.closed.insert(sid)
        try q.say(["t": "web-close", "sid": sid])
    }
    try q.serve(q.web.streams.dropFirst(2))
    #expect(q.waiting.count < 40)
    try q.read(1000)
    for _ in 0..<10 {
        try q.serve(q.web.streams.dropFirst(2))
        try q.read(1000)
    }
    #expect(q.got[3, default: 0] > 1 << 20)
}

/// mihomo закрыл соединение, пока конец страницы ждал места: закрытие приходит после последних байт.
@MainActor
@Test func closingWaitsForTheRestOfTheStream() throws {
    let p = try SlowPhone()
    for id in 1...2 { try p.open(id) }
    try p.read(2)
    try p.serve(p.web.streams.prefix(1))
    let sent = p.web.streams[1]
    var pushed = 0
    while !sent.paused {
        sent.onData(Data(count: 24 * 1024))
        pushed += 24 * 1024
    }
    sent.onClose()
    try p.pull()
    #expect(!p.waiting.contains { $0["t"] as? String == "web-closed" })
    try p.read(1000)
    try p.pull()
    try p.read(1000)
    #expect(p.got[2] == pushed && p.closed == [2])
}

/// Ответ на просьбу открыть вкладку потерялся вместе со связью: повтор с тем же req получает ту же вкладку.
@MainActor
@Test func repeatedOpenGetsTheSameTab() async throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let source = FakeTabs()
    rig.host.source = source
    func connect(_ sid: UInt32) throws {
        rig.t = rig.t.addingTimeInterval(1)
        rig.open(sid)
        rig.data(sid, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
        try phone.finish(try #require(rig.lastData(sid)))
    }
    func ask(_ sid: UInt32, _ obj: [String: Any]) throws -> [String: Any] {
        rig.data(sid, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(sid)))
    }
    try connect(1)
    #expect(try ask(1, ["t": "hello", "id": 1])["openReq"] as? Bool == true)
    let start = source.tabs.count
    let new: [String: Any] = ["t": "new", "id": 2, "project": RemoteProject.id("/Users/x/ledger"), "agent": "claude", "text": "тесты", "req": "n1"]
    #expect(try ask(1, new)["tab"] as? String == "new")
    try connect(2)
    let again = try ask(2, new.merging(["id": 3]) { $1 })
    #expect(again["t"] as? String == "opened" && again["tab"] as? String == "new" && again["repeat"] as? Bool == true && again["id"] as? Int == 3)
    #expect(source.tabs.count == start + 1)
    // другой req и старый телефон без него открывают новую
    _ = try ask(2, new.merging(["req": "n2"]) { $1 })
    _ = try ask(2, new.filter { $0.key != "req" })
    _ = try ask(2, new.filter { $0.key != "req" })
    #expect(source.tabs.count == start + 4)
    // отказ не запоминается: причину могли исправить
    source.directDefault = true
    #expect(try ask(2, new.merging(["req": "n3"]) { $1 })["error"] as? String == "route")
    source.directDefault = false
    #expect(try ask(2, new.merging(["req": "n3"]) { $1 })["tab"] as? String == "new")

    // открывшуюся вкладку уже закрыли: повтор открывает новую, а не ведет в никуда
    let count = source.tabs.count
    source.tabs.removeAll { $0.id == "new" }
    let reopened = try ask(2, new.merging(["req": "n3"]) { $1 })
    #expect(reopened["tab"] as? String == "new" && reopened["repeat"] == nil && source.tabs.count { $0.id == "new" } == 1 && count > 1)

    // параллельная задача создается не сразу: связь оборвалась раньше, повтор ждет ту же
    source.slowParallel = true
    let task: [String: Any] = ["t": "parallel-new", "id": 5, "project": RemoteProject.id("/Users/x/ledger"), "text": "почини", "req": "p1"]
    rig.data(2, try phone.seal(task))
    try connect(3)
    let before = rig.frames.count
    rig.data(3, try phone.seal(task))
    for _ in 0..<200 where rig.frames.count == before { try await Task.sleep(for: .milliseconds(10)) }
    #expect(try phone.open(try #require(rig.lastData(3)))["tab"] as? String == "par" && source.parallel.count == 1)
    #expect(try ask(3, task)["repeat"] as? Bool == true && source.parallel.count == 1)
}

/// Новое название с телефона: Mac чистит его, отвечает после записи, а отказ доходит до телефона.
@MainActor
@Test func aPhoneRenamesATab() async throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let source = FakeTabs()
    rig.host.source = source
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) async throws -> [String: Any] {
        let before = rig.frames.count
        rig.data(1, try phone.seal(obj))
        for _ in 0..<200 where rig.frames.count == before { try await Task.sleep(for: .milliseconds(10)) }
        return try phone.open(try #require(rig.lastData(1)))
    }
    func rename(_ tab: String, _ title: Any?) async throws -> [String: Any] {
        var msg: [String: Any] = ["t": "tab-rename", "id": 2, "tab": tab]
        msg["title"] = title
        return try await ask(msg)
    }
    #expect(try await ask(["t": "hello", "id": 1])["tabRename"] as? Bool == true)
    #expect(try await rename("a", "  Новое \n название ")["t"] as? String == "ok")
    #expect(source.tabs.first { $0.id == "a" }?.title == "Новое название")
    for bad: Any? in ["", " \n ", "a\u{1b}[31m", String(repeating: "x", count: 201), 5, nil] {
        #expect(try await rename("a", bad)["error"] as? String == "bad-text")
    }
    #expect(try await rename("t", "x")["error"] as? String == "read-only")
    #expect(try await rename("zzz", "x")["error"] as? String == "no-tab")
    source.renameFails = true
    #expect(try await rename("a", "Другое")["error"] as? String == "failed")
    #expect(source.tabs.first { $0.id == "a" }?.title == "Новое название")
}

/// Тот же вопрос "Do you want to proceed?", но уже о другой команде: нажатие с телефона туда не попадает.
@MainActor
@Test func choiceAnswersOnlyTheQuestionThePhoneSaw() throws {
    func dialog(_ command: String, width: Int = 80) throws -> RemoteChoice {
        let rule = String(repeating: "─", count: 40)
        let text = command.count > width ? [String(command.prefix(width)), String(command.dropFirst(width))] : [command]
        return try #require(RemoteInput.dialogChoice([rule, " Bash command", ""] + text + [" Do you want to proceed?", " ❯ 1. Yes", "   2. No"]))
    }
    let safe = try dialog("git status"), other = try dialog("rm -rf build")
    #expect(safe.question == other.question && safe.options == other.options && safe != other)
    let narrow = try dialog("npm run build", width: 5), wide = try dialog("npm run build")
    #expect(narrow.mark == wide.mark)  // терминал сузили

    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let source = FakeTabs()
    rig.host.source = source
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> [String: Any] {
        rig.data(1, try phone.seal(obj))
        return try phone.open(try #require(rig.lastData(1)))
    }
    let tab = try #require(source.tabs.first { !$0.readOnly }).id
    source.choice = safe
    // канал вопроса еще не видел, метки нет: сверять не с чем
    #expect(try ask(["t": "choice-key", "id": 9, "tab": tab, "key": "1", "question": safe.question])["error"] as? String == "gone")
    let shown = try #require(try ask(["t": "screen", "id": 1, "tab": tab, "x": 1])["choice"] as? [String: Any])
    #expect(shown["mark"] as? String == safe.mark)
    source.choice = other
    let press: [String: Any] = ["t": "choice-key", "id": 2, "tab": tab, "key": "1", "question": safe.question]
    let marked = press.merging(["mark": safe.mark]) { a, _ in a }
    #expect(try ask(marked)["error"] as? String == "gone")
    #expect(try ask(press)["error"] as? String == "gone")  // старый телефон метку не шлет: помним, что он видел
    source.choice = safe
    #expect(try ask(press)["t"] as? String == "ok")
    #expect(try ask(marked)["t"] as? String == "ok")
}

/// Экран не изменился: телефон получает метку, а не весь экран еще раз.
@MainActor
@Test func sameScreenIsNotSentAgain() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let source = FakeTabs()
    rig.host.source = source
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func ask(_ obj: [String: Any]) throws -> (size: Int, reply: [String: Any]) {
        rig.data(1, try phone.seal(obj))
        let data = try #require(rig.lastData(1))
        return (data.count, try phone.open(data))
    }
    #expect(try ask(["t": "hello", "id": 1]).reply["screenHash"] as? Bool == true)
    let first = try ask(["t": "screen", "id": 2, "tab": "a"])
    let hash = try #require(first.reply["hash"] as? String)
    #expect(hash.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil)
    let same = try ask(["t": "screen", "id": 3, "tab": "a", "have": hash])
    #expect(same.reply as NSDictionary == ["t": "screen", "id": 3, "tab": "a", "hash": hash, "same": true] as NSDictionary)
    #expect(same.size < 600 && first.size > 20_000)
    // номер запроса в метку не входит, а вопрос, подсказка и все остальное входят
    source.suggestion = "почини тест"
    let changed = try ask(["t": "screen", "id": 4, "tab": "a", "have": hash]).reply
    #expect(changed["same"] == nil && changed["hash"] as? String != hash && changed["suggestion"] as? String == "почини тест")
    // история берется кусками и метки не имеет
    let piece = try ask(["t": "screen", "id": 5, "tab": "a", "from": 100, "to": 110, "have": hash]).reply
    #expect(piece["hash"] == nil && (piece["lines"] as? [String])?.count == 10)
}

/// Вопрос открылся, пока телефон показывал прежний экран: «2» или Enter ответили бы на то, чего человек не видел.
@MainActor
@Test func keyNeedsTheMarkOfTheOpenQuestion() throws {
    let rule = String(repeating: "─", count: 40)
    func dialog(_ command: String) -> [String] { [rule, " Bash command", "", command, " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"] }
    let shown = try #require(RemoteInput.dialogChoice(dialog("git status"))), other = try #require(RemoteInput.dialogChoice(dialog("rm -rf build")))
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let source = FakeTabs()
    rig.host.source = source
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    func press(_ key: String, _ mark: String? = nil) throws -> String? {
        rig.data(1, try phone.seal(["t": "key", "id": 1, "tab": "a", "key": key].merging(mark.map { ["mark": $0] } ?? [:]) { $1 }))
        let got = try phone.open(try #require(rig.lastData(1)))
        return got["error"] as? String ?? got["t"] as? String
    }
    rig.data(1, try phone.seal(["t": "hello", "id": 1]))
    #expect(try phone.open(try #require(rig.lastData(1)))["keyMark"] as? Bool == true)
    #expect(try press("2") == "ok" && press("enter", shown.mark) == "ok")  // вопроса нет
    source.choice = shown
    let before = source.typed.count
    #expect(try press("2") == "waiting" && press("enter") == "waiting" && press("y", other.mark) == "waiting")
    #expect(source.typed.count == before)
    #expect(try press("2", shown.mark) == "ok" && press("enter", shown.mark) == "ok")
    for key in ["esc", "ctrl-c", "up", "down", "ctrl-o", "ctrl-e"] { #expect(try press(key) == "ok") }
    // оценка сессии над полем ввода берет только цифры
    source.choice = RemoteChoice(kind: "survey", title: nil, question: "How is Claude doing this session?", options: [.init(key: "1", label: "Bad"), .init(key: "0", label: "Dismiss")])
    #expect(try press("1") == "waiting" && press("enter") == "ok" && press("1", source.choice?.mark) == "ok")

    // разрешение, которое телефон показывает своим листом или еще не показал: метки нет, клавишей не ответить
    let lines = ["⏺ Запускаю"] + dialog("rm -rf build")
    #expect(RemoteInput.question(lines, agent: "claude", choice: nil, sheet: true) == RemoteKeyQuestion(mark: nil))
    #expect(RemoteInput.question(lines, agent: "claude", choice: nil, sheet: false) == RemoteKeyQuestion(mark: nil))
    #expect(RemoteInput.question(lines, agent: "claude", choice: other, sheet: false)?.mark == other.mark)
    // меню без известных пунктов и поле ввода
    #expect(RemoteInput.question(["⏺ Готово", rule, " Select model", "   Opus"], agent: "claude", choice: nil, sheet: false) == nil)
    #expect(RemoteInput.question(["⏺ Готово", rule, "❯ ", rule, "  opus"], agent: "claude", choice: nil, sheet: true) == nil)
}

/// Планшету на кухне можно смотреть и отвечать, старому телефону только слушать push. Остальное Mac не делает, что бы
/// ни прислало приложение.
@MainActor
@Test func deviceDoesOnlyWhatItsLevelAllows() throws {
    var phone = Phone()
    let record = RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"), access: "answer")
    let rig = Rig(phones: [record])
    let source = FakeTabs(), approvals = FakeApprovals()
    approvals.list = [RemoteApproval(rid: "r1", sid: "s", tool: "Bash", text: "npm test\n--all", note: "", cut: false, warning: "", project: "orbit-ios",
                                     title: "", agent: "", at: 1, tab: "a")]
    rig.host.source = source
    rig.host.approvals = approvals
    var journal: [RemoteJournal.Entry] = []
    rig.host.onAction = { journal.append($0) }
    func enter(_ sid: UInt32) throws {
        rig.open(sid)
        rig.data(sid, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
        try phone.finish(try #require(rig.lastData(sid)))
    }
    func ask(_ sid: UInt32, _ obj: [String: Any]) throws -> [String: Any] {
        rig.data(sid, try phone.seal(obj.merging(["id": 1]) { $1 }))
        return try phone.open(try #require(rig.lastData(sid)))
    }
    func result(_ sid: UInt32, _ obj: [String: Any]) throws -> String {
        let got = try ask(sid, obj)
        return got["error"] as? String ?? got["t"] as? String ?? ""
    }
    let project = RemoteProject.id("/Users/x/ledger")
    try enter(1)
    var hello = try ask(1, ["t": "hello"])
    #expect(hello["access"] as? String == "answer" && hello["screenHash"] as? Bool == true)
    // старое приложение про access не знает, но прячет кнопки без этих полей
    #expect(["restart", "parallel", "direct", "newFiles", "moveToClaude", "queueEdit", "models", "efforts", "tabResume", "tabMove", "tabRename"].allSatisfy { hello[$0] == nil })
    #expect(try result(1, ["t": "tabs"]) == "tabs" && result(1, ["t": "screen", "tab": "a"]) == "screen" && result(1, ["t": "projects"]) == "projects")
    #expect(try result(1, ["t": "send", "tab": "a", "text": "дальше", "req": "q1"]) == "sent")
    #expect(try result(1, ["t": "approval", "rid": "r1", "decision": "allow"]) == "ok" && approvals.answered.count == 1)
    let typed = source.typed.count, tabs = source.tabs.count
    for op: [String: Any] in [["t": "new", "project": project, "agent": "claude", "text": "x", "direct": true], ["t": "close", "tab": "a"], ["t": "mode-set", "mode": "humanize", "on": true],
                              ["t": "app-restart"], ["t": "update", "install": true], ["t": "tab-set", "tab": "a", "awake": true], ["t": "tab-resume", "tab": "a"], ["t": "tab-move", "tab": "a", "after": "t"], ["t": "tab-rename", "tab": "a", "title": "x"], ["t": "model-set", "tab": "a", "model": "sonnet"],
                              ["t": "parallel-new", "project": project, "text": "x"], ["t": "web-open"], ["t": "queue-edit", "tab": "a"], ["t": "subtask-stop", "tab": "a", "kind": "agent", "item": "1"],
                              ["t": "file", "project": project, "req": "f", "name": "a", "size": 1, "part": 0, "parts": 1, "data": "AA=="],
                              ["t": "key", "tab": "a", "key": "ctrl-c"], ["t": "key", "tab": "a", "key": "enter", "mark": "старая"], ["t": "будущее"]] {
        #expect(try result(1, op) == "not-allowed", "\(op["t"] ?? "")")
    }
    #expect(source.typed.count == typed && source.tabs.count == tabs && source.restarts == 0 && source.status.modes["humanize"] == false && source.setCalls.isEmpty)
    // клавишей можно ответить на вопрос, который сейчас на экране
    let rule = String(repeating: "─", count: 40)
    source.choice = RemoteInput.dialogChoice([rule, " Bash command", "", "ls", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"])
    #expect(try result(1, ["t": "key", "tab": "a", "key": "1", "mark": try #require(source.choice?.mark)]) == "ok")
    #expect(journal.map(\.what) == [.wrote, .allowed, .answered] && journal.allSatisfy { $0.phone == "p1" })
    #expect(journal[0].place == "ledger" && journal[0].text == nil && journal[1].text == "npm test")

    // уровень поменяли на Mac: канал закрывается, новый hello называет новый
    var less = try #require(rig.saved.last?.first)
    #expect(less.seen == rig.t.timeIntervalSince1970)
    less.access = "alerts"
    rig.host.update(phones: [less])
    #expect(rig.closed(1))
    try enter(2)
    hello = try ask(2, ["t": "hello"])
    #expect(hello["access"] as? String == "alerts" && hello["keyMark"] == nil)
    #expect(try result(2, ["t": "tabs"]) == "not-allowed" && result(2, ["t": "approvals"]) == "not-allowed" && result(2, ["t": "send", "tab": "a", "text": "x", "req": "q2"]) == "not-allowed")
    #expect(try result(2, ["t": "push", "token": "abc"]) == "ok")
    // отозвали: уходящий канал не возвращает телефон в список
    rig.t = rig.t.addingTimeInterval(60)
    let saves = rig.saved.count
    rig.host.update(phones: [])
    #expect(rig.closed(2) && rig.saved.count == saves)

    // полный доступ, как раньше
    var all = Phone()
    rig.host.update(phones: [RemoteStore.Phone(id: "p2", pub: all.key.publicKey.b64u, token_sha256: sha("tok2"))])
    rig.open(3)
    rig.data(3, try all.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try all.finish(try #require(rig.lastData(3)))
    rig.data(3, try all.seal(["t": "hello"]))
    let full = try all.open(try #require(rig.lastData(3)))
    #expect(full["access"] as? String == "all" && full["direct"] as? Bool == true)
    rig.data(3, try all.seal(["t": "new", "project": project, "agent": "claude", "text": "тесты", "direct": true]))
    #expect(journal.last == .init(at: rig.t.timeIntervalSince1970, phone: "p2", what: .opened, place: "ledger", direct: true))
    rig.t = rig.t.addingTimeInterval(300)
    rig.host.receive(RelayFrame.sid(RelayFrame.close, 3))
    #expect(rig.saved.last?.first?.seen == rig.t.timeIntervalSince1970)

    // Mac, который управляет этим, узнает уровень из hello; старый Mac его не называет
    #expect(RemoteMacHello(hello).access == .alerts && RemoteMacHello(full).access == .all && RemoteMacHello(["t": "hello"]).access == .all)
}

@Test func deviceLevelFromANewerVersionIsNotFullAccess() {
    #expect(RemoteAccess(stored: nil) == .all && RemoteAccess(stored: "answer") == .answer && RemoteAccess(stored: "read-only") == .alerts)
}

@Test func journalKeepsTheLastActionsOfEveryDevice() throws {
    let dir = NSTemporaryDirectory() + "remote-journal-" + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let journal = RemoteJournal(dir: dir)
    journal.add(.init(at: 1, phone: "old", what: .opened, place: "ledger", direct: true))
    // переписка в одной вкладке занимает одну строку
    for at in 2...4 { journal.add(.init(at: Double(at), phone: "p", what: .wrote, place: "orbit-ios")) }
    #expect(journal.entries(of: "p") == [.init(at: 4, phone: "p", what: .wrote, place: "orbit-ios")])
    for i in 0..<60 { journal.add(.init(at: Double(10 + i), phone: "p", what: .allowed, text: "cmd \(i)")) }
    #expect(journal.entries(of: "p").count == RemoteJournal.kept && journal.entries(of: "p").first?.text == "cmd 59")
    #expect(journal.entries(of: "old").count == 1)
    let mode = try FileManager.default.attributesOfItem(atPath: dir + "/journal.json")[.posixPermissions] as? Int
    #expect(mode == 0o600)
    #expect(journal.entries(of: "old")[0].line(L("ru")) == "открыл прямую сессию в ledger")
    #expect(RemoteJournal.Entry(at: 1, phone: "p", what: .allowed, text: "npm test").line(L("en")) == "allowed npm test")
}

/// Запись, которой эта версия не знает, не прячет остальные и не стирается следующей.
@Test func journalSurvivesAnEntryFromANewerVersion() throws {
    let dir = NSTemporaryDirectory() + "remote-journal-" + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let old = #"[{"at":1,"phone":"p","what":"opened","place":"ledger"},{"at":2,"phone":"p","what":"future","extra":{"n":1}}]"#
    try RemoteStore.write(RemoteJournal.fileName, Data(old.utf8), dir: dir)
    let journal = RemoteJournal(dir: dir)
    #expect(journal.entries().map(\.at) == [1])
    journal.add(.init(at: 3, phone: "p", what: .finished, place: "ledger", text: "par/x", action: "drop", force: true))
    #expect(journal.entries(of: "p").map(\.at) == [3, 1])
    #expect(try String(contentsOfFile: dir + "/journal.json", encoding: .utf8).contains("future"))
}

/// Потеряли телефон: в журнале видно выброшенную ветку и вкладку, с которой сняли строгий режим.
@MainActor
@Test func journalShowsFinishedTasksAndTabSwitches() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))]), source = FakeTabs()
    rig.host.source = source
    var journal: [RemoteJournal.Entry] = []
    rig.host.onAction = { journal.append($0) }
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    let project = RemoteProject.id("/Users/x/ledger")
    let ops: [[String: Any]] = [
        ["t": "tab-set", "tab": "a", "strict": false, "awake": false], ["t": "tab-set", "tab": "a", "awake": true], ["t": "tab-set", "tab": "t", "strict": true],
        ["t": "parallel-finish", "project": project, "branch": "par/x", "action": "pr"], ["t": "parallel-finish", "project": project, "branch": "par/live", "action": "drop"],
        ["t": "parallel-finish", "project": project, "branch": "par/x", "action": "merge", "force": true],
        ["t": "parallel-finish", "project": project, "branch": "par/x", "action": "drop", "force": true],
    ]
    for op in ops {
        rig.data(1, try phone.seal(op.merging(["id": 1]) { $1 }))
        _ = try phone.open(try #require(rig.lastData(1)))
    }
    // то, что уже стояло, и отказы в журнал не идут
    #expect(journal.map { $0.line(L("en")) } == ["switched the mode strict off in ledger", "switched the mode awake on in ledger", "asked to merge par/x through a PR in ledger",
                                                 "asked to merge par/x in ledger", "asked to drop par/x from ledger with its unmerged work"])
    #expect(journal.last?.line(L("ru")) == "попросил выбросить par/x из ledger вместе с невлитой работой")
    #expect(RemoteJournal.Entry(at: 1, phone: "p", what: .mode, text: "guard off").line(L("en")) == "switched the mode guard off")
}

/// Телефон уснул, а канал еще числится открытым: событие приходит через push, когда канал закрылся.
@MainActor
@Test func eventOfASilentPhoneGoesToPush() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"), fcm: "t")])
    let source = FakeTabs()
    source.tabs[0].status = "waiting"
    let tab = source.tabs[0].id
    rig.host.source = source
    var pushed: [(String, [RemotePushEvent])] = []
    rig.host.onUnheard = { pushed.append(($0, $1)) }
    rig.host.ready(flags: 0x07)
    func connect(_ sid: UInt32) throws {
        rig.open(sid)
        rig.data(sid, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
        try phone.finish(try #require(rig.lastData(sid)))
        rig.data(sid, try phone.seal(["t": "tabs", "id": 1]))
        rig.t += 1
    }
    let event = RemotePushEvent(kind: "waiting", tab: tab)
    func close(_ sid: UInt32) { rig.host.receive(RelayFrame.sid(RelayFrame.close, sid)) }

    try connect(1)
    rig.host.expect([event], from: ["p1"])
    #expect(rig.frames.last == RelayFrame.sid(RelayFrame.probe, 1))
    #expect(pushed.isEmpty)
    close(1)
    #expect(pushed.count == 1 && pushed[0].0 == "p1" && pushed[0].1 == [event])

    // телефон отозвался: закрытие после этого обычное
    try connect(2)
    rig.host.expect([event], from: ["p1"])
    rig.data(2, try phone.seal(["t": "tabs", "id": 2]))
    close(2)
    #expect(pushed.count == 1)

    // агент уже не ждет: поздно сообщать
    try connect(3)
    rig.host.expect([event], from: ["p1"])
    source.tabs[0].status = "busy"
    close(3)
    #expect(pushed.count == 1)

    // пропала связь самого Mac: отправляем, когда ретранслятор снова готов
    source.tabs[0].status = "waiting"
    try connect(4)
    rig.host.expect([event], from: ["p1"])
    rig.host.disconnected()
    #expect(pushed.count == 1)
    rig.host.ready(flags: 0x03)
    #expect(pushed.count == 2)

    // старый ретранслятор закрыл бы ящик на незнакомом кадре
    try connect(5)
    let before = rig.frames.count
    rig.host.expect([event], from: ["p1"])
    #expect(rig.frames.count == before)
}

/// Ответ больше одного сообщения Noise: отказ на этот запрос, а канал живет дальше.
@MainActor
@Test func remoteAnswerOverTheLimitIsARefusal() throws {
    var phone = Phone()
    let rig = Rig(phones: [RemoteStore.Phone(id: "p1", pub: phone.key.publicKey.b64u, token_sha256: sha("tok"))])
    let tabs = FakeTabs()
    tabs.bigCommands = true
    rig.host.source = tabs
    rig.open(1)
    rig.data(1, try phone.hello(.ik, mac: rig.mac.publicKey, ts: rig.t))
    try phone.finish(try #require(rig.lastData(1)))
    rig.data(1, try phone.seal(["t": "commands", "id": 5, "tab": "a"]))
    let refused = try phone.open(try #require(rig.lastData(1)))
    #expect(refused["error"] as? String == "too-big" && refused["id"] as? Int == 5)
    rig.data(1, try phone.seal(["t": "tabs", "id": 6]))
    #expect(try phone.open(try #require(rig.lastData(1)))["id"] as? Int == 6)
}

@Test func remoteSubtasksListRunningFirstWithinLimits() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let agents = [
        SubAgent(id: "a1", description: "Read the docs", type: "Explore", file: "/x/a1.jsonl", modified: now.addingTimeInterval(-60), finished: true),
        SubAgent(id: "a2", description: String(repeating: "long ", count: 80), type: "general-purpose", file: "/x/a2.jsonl", modified: now, finished: false),
    ]
    let shells = [
        BackgroundShell(id: "s1", description: "tests", command: "swift test", output: nil, started: now.addingTimeInterval(-300),
                        status: "failed", exitCode: 1, finishedAt: now.addingTimeInterval(-200)),
        BackgroundShell(id: "s2", description: "server", command: "npm run dev", output: nil, started: now, status: nil, exitCode: nil, finishedAt: nil),
    ]
    let subs = RemoteSubtasks.of(children: [(id: "c1", title: "Drop files", project: "agentmeister · par/drop-files", running: true, status: "busy")],
                                 agents: agents, shells: shells)
    #expect(subs.tabs.first?.branch == "par/drop-files")
    #expect(subs.agents.map(\.id) == ["a2", "a1"] && subs.agents[0].text.count == RemoteSubtasks.maxText)
    #expect(subs.shells.map(\.state) == ["running", "failed"] && subs.shells[1].code == 1)
    let json = subs.json
    #expect((json["shells"] as? [[String: Any]])?.first?["code"] == nil)
    #expect(RemoteSubtasks().isEmpty && !subs.isEmpty)
}

@Test func macKeyFingerprintMatchesThePhone() {
    // телефон: SHA-256 ключа, первые 6 байт, по 4 знака через " · " (SettingsComponent.fingerprint)
    let key = Data(repeating: 4, count: 65)
    let hex = SHA256.hash(data: key).prefix(6).map { String(format: "%02X", $0) }.joined()
    #expect(RemoteHost.fingerprint(key) == [hex.prefix(4), hex.dropFirst(4).prefix(4), hex.dropFirst(8)].map(String.init).joined(separator: " · "))
}

@Test func remoteScreenFindsTrustDialogWithoutNumbers() {
    let rule = String(repeating: "─", count: 40)
    // вопрос о доверии домашней папке: у пунктов нет номеров, выбранный отмечен стрелкой
    let trust = ["→ ~ · normal · via proxy main strict", rule, " Accessing workspace:", "", " /Users/mnrh", "",
                 " Quick safety check: Is this a project you created or one you trust? (Like your own code, a",
                 " well-known open source project, or work from your team). If not, take a moment to review",
                 " what's in this folder first.", "", " Security guide", "", " ❯ No, exit", "   Yes, I trust this folder", "",
                 " Enter to confirm · Esc to cancel"]
    let d = RemoteInput.dialogChoice(trust)
    #expect(d?.kind == "dialog" && d?.title == nil && d?.question == "Accessing workspace: /Users/mnrh")
    #expect(d?.options.map(\.key) == ["1", "2"] && d?.options.map(\.label) == ["No, exit", "Yes, I trust this folder"])
    #expect(d?.selected == 0)
    #expect(RemoteInput.dialogOpen(trust, agent: "claude", waiting: false))
    #expect(RemoteInput.composerStart(trust, agent: "claude") == trust.count)
    // ответ: стрелки от выбранного пункта и Enter
    #expect(d?.arrowPresses("2") == ["down", "enter"])
    #expect(d?.arrowPresses("1") == ["enter"])
    #expect(d?.arrowPresses("3") == nil)
    // стрелку сдвинули на Mac: вопрос тот же, ответ считается от нового места
    var moved = trust
    moved[12] = "   No, exit"
    moved[13] = " ❯ Yes, I trust this folder"
    let m = RemoteInput.dialogChoice(moved)
    #expect(m == d && m?.mark == d?.mark && m?.selected == 1 && m?.arrowPresses("1") == ["up", "enter"])
    // у нумерованного диалога ответ цифрой
    let numbered = RemoteInput.dialogChoice([rule, " Bash command", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " Esc to cancel"])
    #expect(numbered?.selected == nil && numbered?.arrowPresses("1") == nil)
    // без подсказки "Enter to confirm", без стрелки или с разной колонкой текста: не диалог
    #expect(RemoteInput.dialogChoice(Array(trust.dropLast())) == nil)
    #expect(RemoteInput.dialogChoice(trust.map { $0.replacingOccurrences(of: "❯", with: " ") }) == nil)
    var ragged = trust
    ragged[13] = "     Yes, I trust this folder"
    #expect(RemoteInput.dialogChoice(ragged) == nil)
}

/// Много вкладок с кольцом подзадач и длинными названиями: список все равно одним сообщением Noise.
@Test func tabsListFitsOneNoiseMessage() throws {
    let ring = (0..<40).map { RemoteTab.RingItem(id: "agent-" + String(repeating: "f", count: 32) + "\($0)", state: "running") }
    let tabs = (0..<60).map { i in
        RemoteTab(id: UUID().uuidString, title: String(repeating: "Заголовок ", count: 40), project: "project-\(i)", agent: "claude",
                  status: "busy", direct: false, strict: false, readOnly: false, ring: ring)
    }
    let small = Array(tabs.prefix(2))
    #expect(RemoteTab.wire(small).count == 2)
    #expect((RemoteTab.wire(small)[0]["ring"] as? [Any])?.count == 40)  // влезает и так: ничего не урезано
    let wire = RemoteTab.wire(tabs)
    let data = try JSONSerialization.data(withJSONObject: ["t": "tabs", "id": 1, "tabs": wire])
    #expect(data.count <= NoiseCrypto.maxPlaintext)
    #expect(wire.count == 60)
}

/// Длинный текст иероглифами (3 байта на знак): box короче 2048 знаков, иначе ретранслятор молча выбросил бы push.
@Test func pushBoxFitsTheRelayLimit() throws {
    let key = Data(repeating: 9, count: 32).b64u
    let e = RemotePushEvent(kind: "done", tab: "t1", title: String(repeating: "Заголовок ", count: 20), project: "agentmeister",
                            text: String(repeating: "長い答え ", count: 200))
    #expect(try #require(e.sealed(key: key)).count > RemoteHost.pushBoxLimit)
    let box = try #require(e.sealed(key: key, fitting: RemoteHost.pushBoxLimit))
    #expect(box.count <= RemoteHost.pushBoxLimit)
    let got = try #require(RemotePushEvent.open(box, key: key, kind: "done"))
    #expect((got["text"] as? String)?.hasPrefix("長い答え") == true)
    let short = RemotePushEvent(kind: "done", tab: "t1", title: "Релиз", text: "готово")
    #expect(short.sealed(key: key, fitting: RemoteHost.pushBoxLimit).flatMap { RemotePushEvent.open($0, key: key, kind: "done")?["text"] as? String } == "готово")
}

/// 64 устройства: новый QR не показывается, иначе 65-й токен на ретрансляторе закрыл бы ящик.
@MainActor
@Test func pairingStopsAtTheRelayTokenLimit() {
    let phones = (0..<RemoteHost.maxPhones).map { RemoteStore.Phone(id: "p\($0)", pub: "k", token_sha256: String(repeating: "0", count: 64)) }
    let rig = Rig(phones: phones)
    rig.host.ready()
    rig.frames.removeAll()
    #expect(rig.host.startPairing() == .failed(.tooMany))
    #expect(rig.states.last == .failed(.tooMany))
    #expect(rig.frames.isEmpty)  // одноразовый токен QR не ушел
    let fewer = Rig(phones: Array(phones.dropLast()))
    guard case .waiting = fewer.host.startPairing() else { Issue.record("no QR"); return }
}
