import AppKit
import CryptoKit
import Foundation
import SwiftTerm
import Network
import SwiftUI
import Testing
@testable import Agentmeister

// Этот Mac управляет другим: клиент (RemoteMac*.swift) против настоящей принимающей стороны (RemoteHost).
// Ретранслятор в большинстве тестов подделка в памяти с теми же правилами, в последнем настоящий relay.py на 127.0.0.1.

private let box = "mbx-test-0123456789abcdef"

@MainActor
private final class FakeSocket: RelaySocket {
    let sid: UInt32
    private unowned let net: Net
    private var queue: [Result<RelayMessage, Error>] = []
    private var waiter: CheckedContinuation<RelayMessage, Error>?
    private(set) var dead = false
    var entered = false

    init(_ sid: UInt32, _ net: Net) { self.sid = sid; self.net = net }

    func deliver(_ result: Result<RelayMessage, Error>) {
        if let w = waiter { waiter = nil; w.resume(with: result) } else { queue.append(result) }
    }

    func end(_ code: Int) {
        guard !dead else { return }
        dead = true
        deliver(.failure(RemoteMacError.closed(code)))
    }

    func send(_ message: RelayMessage) { if !dead { net.fromClient(self, message) } }

    func receive() async throws -> RelayMessage {
        if !queue.isEmpty { return try queue.removeFirst().get() }
        if dead { throw RemoteMacError.closed(0) }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }

    func close() {
        guard !dead else { return }
        end(0)
        net.left(self)
    }
}

/// Ретранслятор и Mac за ним.
@MainActor
private final class Net {
    var t = Date(timeIntervalSince1970: 1_765_500_000)
    let macKey = SoftwareNoiseKey()
    let tabs = FakeTabs()
    let approvals = FakeApprovals()
    private(set) var host: RemoteHost!
    private(set) var states: [RemotePairing] = []
    private(set) var phones: [RemoteStore.Phone] = []
    private var tokens: [Data: Bool] = [:]
    private(set) var sockets: [FakeSocket] = []
    var dials = 0
    /// Mac в сети.
    var up = true
    /// Сколько байт Mac прислал.
    var bytes = 0
    /// Ответы Mac до клиента не доходят, соединение при этом выглядит живым.
    var mute = false
    /// Ответы Mac пока лежат в сети: дойдут по порядку, когда сеть отпустит.
    var held: [() -> Void]? = nil
    /// Код, которым ретранслятор закрывает новое подключение.
    var refuse: Int?

    init() {
        host = RemoteHost(macKey: macKey, mailbox: box, relayURL: "https://relay.example", pageURL: "https://phone.example",
                          phones: [], now: { [unowned self] in self.t }) { [unowned self] in self.fromHost($0) }
        host.source = tabs
        host.approvals = approvals
        host.onPairing = { [unowned self] in self.states.append($0) }
        host.onPhonesChanged = { [unowned self] in self.phones = $0 }
        host.ready()
    }

    var live: [FakeSocket] { sockets.filter { !$0.dead } }

    func dial(_ url: URL) -> RelaySocket {
        #expect(url.absoluteString == "wss://relay.example/v1/mailbox/\(box)/client")
        dials += 1
        let s = FakeSocket(UInt32(dials), self)
        sockets.append(s)
        return s
    }

    func fromClient(_ s: FakeSocket, _ message: RelayMessage) {
        switch message {
        case .text(let text):
            if let refuse { return s.end(refuse) }
            let o = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]
            let hash = NoiseCrypto.sha256(Data((o?["token"] ?? "").utf8))
            guard up, !s.entered, let once = tokens[hash] else { return s.end(4404) }
            if once { tokens[hash] = nil }
            s.entered = true
            host.receive(RelayFrame.sid(RelayFrame.open, s.sid))
            s.deliver(.success(.text("ready")))
        case .data(let d):
            guard s.entered else { return s.end(1003) }
            host.receive(RelayFrame.sid(RelayFrame.data, s.sid, d))
        }
    }

    func left(_ s: FakeSocket) { if s.entered { host.receive(RelayFrame.sid(RelayFrame.close, s.sid)) } }

    private func fromHost(_ frame: Data) {
        let body = Data(frame.dropFirst())
        switch frame.first {
        case RelayFrame.tokenAdd: tokens[Data(body.prefix(32))] = body[32] & 1 == 1
        case RelayFrame.tokenDel: tokens[body] = nil
        case RelayFrame.tokensClear: tokens = [:]
        case RelayFrame.data, RelayFrame.close:
            let sid = body.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            guard let s = sockets.first(where: { $0.sid == sid && !$0.dead }) else { return }
            bytes += frame.count
            if frame.first == RelayFrame.close { s.end(1000) } else if !mute {
                let deliver = { s.deliver(.success(.data(Data(body.dropFirst(4))))) }
                if held == nil { deliver() } else { held?.append(deliver) }
            }
        default: break
        }
    }

    /// Связь пропала у всех сразу.
    func drop(_ code: Int = 0) {
        for s in live { s.end(code); left(s) }
    }

    var link: String {
        guard case .waiting(let link, _) = states.last else { return "" }
        return link
    }
}

@MainActor
final class FakeKeys: RemoteMacKeys {
    /// Сколько раз человека спросили.
    var asked = 0
    var refuse = false
    private var open = false

    func unlock() async throws {
        if open { return }
        asked += 1
        await Task.yield()
        if refuse { throw RemoteMacError.locked }
        open = true
    }

    func lock() { open = false }

    func create() throws -> (key: NoiseKey, stored: RemoteMac.StoredKey) {
        let key = P256.KeyAgreement.PrivateKey()
        return (SoftwareNoiseKey(key), .init(kind: "test", data: key.rawRepresentation.b64u))
    }

    func createAlert() throws -> (key: NoiseKey, stored: RemoteMac.StoredKey) {
        var made = try create()
        made.stored.kind = "alert"
        return made
    }

    func open(_ stored: RemoteMac.StoredKey) throws -> NoiseKey {
        if stored.kind == "test", !open { throw RemoteMacError.locked }
        guard ["test", "alert"].contains(stored.kind), let raw = Data(b64u: stored.data),
              let key = try? P256.KeyAgreement.PrivateKey(rawRepresentation: raw) else { throw RemoteMacError.keyLost }
        return SoftwareNoiseKey(key)
    }
}

@MainActor
private func until(_ what: String, _ cond: () -> Bool) async throws {
    let end = Date().addingTimeInterval(10)
    while !cond() {
        if Date() > end { Issue.record("не дождались: \(what)"); throw CancellationError() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor
private final class Saved { var macs: [RemoteMac] = [] }

@MainActor
private func pairing(_ net: Net, _ keys: FakeKeys, _ saved: Saved, own: String? = nil) -> RemoteMacPairing {
    RemoteMacPairing(keys: keys, dial: { net.dial($0) }, save: { saved.macs.append($0) }, ownMailbox: { own },
                     device: "MacBook Air", now: { net.t }, timeout: 5)
}

@MainActor
private func sas(_ p: RemoteMacPairing) -> String? {
    guard case .confirm(let sas, _) = p.step else { return nil }
    return sas
}

@MainActor
private func paired(_ net: Net, _ keys: FakeKeys) async throws -> RemoteMac {
    let saved = Saved(), p = pairing(net, keys, saved)
    net.host.startPairing()
    p.start(net.link)
    try await until("код") { sas(p) != nil }
    net.host.confirm(code: sas(p)!)
    try await until("сопряжение") { !saved.macs.isEmpty }
    return saved.macs[0]
}

private extension RemoteMacSession.Timing {
    static let fast = Self(request: 5, online: 5, heartbeat: 60, second: 0.01)
}

@MainActor
private func session(_ net: Net, _ mac: RemoteMac, _ keys: FakeKeys, _ timing: RemoteMacSession.Timing = .fast) -> RemoteMacSession {
    RemoteMacSession(mac, keys: keys, dial: { net.dial($0) }, now: { net.t }, timing: timing)
}

private func approval(_ rid: String) -> RemoteApproval {
    RemoteApproval(rid: rid, sid: "11111111-2222-3333-4444-555555555555", tool: "Bash", text: "rm -rf build", note: "", cut: false,
                   warning: "", project: "ledger", title: "Вебхуки", agent: "claude", at: 5, tab: "a")
}

// MARK: код и адреса

@MainActor
@Test func remoteMacReadsThePairingCodeAndRejectsAnythingElse() throws {
    let net = Net()
    net.host.startPairing()
    let code = try RemotePairingCode.parse("  \(net.link)\n", now: net.t)
    #expect(code.relay == "https://relay.example" && code.mailbox == box && code.macKey == net.macKey.publicKey)
    #expect(code.psk.count == 32 && code.expires == net.t.addingTimeInterval(120))
    let bare = String(net.link[net.link.range(of: "amr1:")!.lowerBound...])
    #expect(try RemotePairingCode.parse(bare, now: net.t) == code)
    // секрета и токена в описании нет: оно может попасть в журнал
    #expect(!"\(code)".contains(code.token) && !"\(code)".contains(code.psk.b64u))

    func problem(_ s: String, _ now: Date) -> RemotePairingCode.Problem? {
        do { _ = try RemotePairingCode.parse(s, now: now); return nil } catch { return error as? RemotePairingCode.Problem }
    }
    #expect(problem(bare, net.t.addingTimeInterval(120)) == .expired)
    #expect(problem("привет", net.t) == .notACode)
    #expect(problem("http://phone.example/#" + bare, net.t) == .notACode)
    #expect(problem("amr1:!!!", net.t) == .malformed)

    let good = try JSONSerialization.jsonObject(with: Data(b64u: String(bare.dropFirst(5)))!) as! [String: Any]
    func with(_ key: String, _ value: Any) throws -> String {
        var o = good
        o[key] = value
        return "amr1:" + (try JSONSerialization.data(withJSONObject: o)).b64u
    }
    #expect(problem(try with("v", 2), net.t) == .unsupportedVersion)
    for (key, value) in [("r", "http://relay.example"), ("r", "https://relay.example/x"), ("r", "https://relay.example\n"), ("m", "short"),
                         ("m", box + "/../x"), ("k", Data(count: 65).b64u), ("p", Data(count: 31).b64u), ("t", "x")] {
        #expect(problem(try with(key, value), net.t) == .malformed, "\(key) \(value)")
    }
}

// MARK: сопряжение

@MainActor
@Test func remoteMacPairsAfterTheDigitsAreTypedOnTheOtherMac() async throws {
    let net = Net(), keys = FakeKeys(), saved = Saved(), p = pairing(net, keys, saved)
    net.host.startPairing()
    p.start(net.link)
    try await until("код") { sas(p) != nil }
    let digits = try #require(sas(p))
    #expect(net.states.last == .confirm(device: "MacBook Air", mac: true, attemptsLeft: 3, expires: net.t.addingTimeInterval(120)))
    net.host.confirm(code: digits == "000000" ? "111111" : "000000")
    try await Task.sleep(for: .milliseconds(30))
    #expect(sas(p) == digits && saved.macs.isEmpty)
    net.host.confirm(code: digits)
    try await until("сопряжение") { !saved.macs.isEmpty }
    let mac = saved.macs[0]
    #expect(p.step == .paired(mac))
    #expect(mac.relay == "https://relay.example" && mac.mailbox == box && mac.macKey == net.macKey.publicKey.b64u)
    let phone = try #require(net.phones.first)
    #expect(phone.kind == "mac" && phone.app == .current && phone.app?.platform == "mac")
    #expect(mac.phoneId == phone.id && NoiseCrypto.sha256(Data(mac.token.utf8)).hex == phone.token_sha256)
    #expect(try keys.open(mac.key).publicKey.b64u == phone.pub)
    #expect(!"\(mac)".contains(mac.token))
    #expect(keys.asked == 1)
    try await until("канал сопряжения закрыт") { net.live.isEmpty }
}

@MainActor
@Test func remoteMacPairingTellsWhyItFailed() async throws {
    let net = Net(), keys = FakeKeys(), saved = Saved()
    func run(_ p: RemoteMacPairing, _ link: String, then act: () -> Void = {}) async throws -> RemoteMacPairing.Failure? {
        p.start(link)
        var acted = false
        try await until("конец сопряжения") {
            if sas(p) != nil, !acted { acted = true; act() }
            if case .failed = p.step { return true }
            return false
        }
        if case .failed(let f) = p.step { return f }
        return nil
    }
    let p = pairing(net, keys, saved)

    net.host.startPairing()
    let first = net.link
    #expect(try await run(p, first) { net.host.cancelPairing() } == .macClosed)
    #expect(try await run(p, first) == .codeRejected)  // код одноразовый
    #expect(try await run(p, "привет") == .badCode(.notACode))
    #expect(try await run(pairing(net, keys, saved, own: box), first) == .thisMac)

    // ключ в коде подменили: рукопожатие с настоящим Mac не сходится
    net.host.startPairing()
    var o = try JSONSerialization.jsonObject(with: Data(b64u: String(net.link.split(separator: "#amr1:")[1]))!) as! [String: Any]
    o["k"] = SoftwareNoiseKey().publicKey.b64u
    #expect(try await run(p, "amr1:" + JSONSerialization.data(withJSONObject: o).b64u) == .handshake)
    // сорванная попытка ссылку не сожгла: настоящая с того же QR проходит до кода
    #expect(try await run(p, net.link) { net.host.cancelPairing() } == .macClosed)

    // окно с QR закрыли: ссылка больше не действует
    net.host.startPairing()
    let closed = net.link
    net.host.cancelPairing()
    #expect(try await run(p, closed) == .codeRejected)

    // мест у ретранслятора нет, а пропажа сети это не отказ
    net.host.startPairing()
    net.refuse = 4429
    #expect(try await run(p, net.link) == .busy)
    net.refuse = 1006
    #expect(try await run(p, net.link) == .network)
    net.refuse = nil

    net.host.startPairing()
    let disk = RemoteMacPairing(keys: keys, dial: { net.dial($0) }, save: { _ in throw CocoaError(.fileWriteUnknown) },
                                ownMailbox: { nil }, now: { net.t })
    disk.start(net.link)
    try await until("код") { sas(disk) != nil }
    net.host.confirm(code: sas(disk)!)
    try await until("ошибка записи") { disk.step == .failed(.storage) }

    net.host.startPairing()
    #expect(try await run(p, net.link) { net.drop() } == .network)

    net.host.startPairing()
    keys.lock()
    keys.refuse = true
    let dials = net.dials
    #expect(try await run(p, net.link) == .locked)
    #expect(net.dials == dials)  // без ключа в сеть не ходим, и код остается годным
    #expect(saved.macs.isEmpty)
}

@MainActor
@Test func remoteMacCancelledPairingLeavesNothingBehind() async throws {
    let net = Net(), saved = Saved(), p = pairing(net, FakeKeys(), saved)
    net.host.startPairing()
    p.start(net.link)
    try await until("код") { sas(p) != nil }
    p.cancel()
    #expect(p.step == .idle)
    try await until("канал закрыт") { net.live.isEmpty }
    try await Task.sleep(for: .milliseconds(30))
    #expect(p.step == .idle && saved.macs.isEmpty)
}

// MARK: сеанс

@MainActor
@Test func remoteMacControlsTabsOfTheOtherMac() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    net.approvals.list = [approval("0123456789abcdef")]
    s.start()
    try await until("связь") { s.connection == .online }
    #expect(s.tabs == net.tabs.tabs)
    #expect(s.hello.name == RemoteMacHello.clean(RemoteHost.macName) && s.hello.agents == ["claude", "codex", "agy", "ori"])
    #expect(s.hello.canTranslate && s.hello.canRestart && s.hello.canQueueEdit)
    #expect(s.approvals.map(\.rid) == ["0123456789abcdef"] && s.approvals.first?.text == "rm -rf build" && s.approvals.first?.tab == "a")

    let screen = try await s.screen("a")
    #expect(screen == net.tabs.remoteScreen("a", from: nil, to: nil)!.fit(limit: RemoteHost.screenLimit))
    #expect(try await s.history("a", from: 500, to: 600).rows.first ?? 0 >= 500)
    await #expect(throws: RemoteMacError.refused("no-tab")) { try await s.screen("zz") }

    try await s.send("a", text: "проверь тесты")
    try await s.send("a", text: "стоп", now: true)
    #expect(net.tabs.typed.map(\.1) == ["проверь тесты", "стоп"] && net.tabs.sentNow == [false, true])
    await #expect(throws: RemoteMacError.refused("read-only")) { try await s.send("t", text: "rm -rf /") }
    await #expect(throws: RemoteMacError.tooLong) { try await s.send("a", text: String(repeating: "я", count: 40_000)) }
    try await s.key("a", "ctrl-c")
    #expect(net.tabs.typed.last?.1 == "\u{3}")

    // вкладки и запросы разрешения Mac присылает сам
    net.tabs.tabs[0].status = "busy"
    net.host.refreshTabs()
    try await until("новый статус") { s.tabs.first?.status == "busy" }
    net.host.approvalsChanged(added: [approval("fedcba9876543210")], gone: ["0123456789abcdef"])
    try await until("новый запрос") { s.approvals.map(\.rid) == ["fedcba9876543210"] }
    net.approvals.list = [approval("fedcba9876543210")]
    try await s.answer("fedcba9876543210", allow: false, message: "не надо")
    #expect(net.approvals.answered.map(\.0) == ["fedcba9876543210"] && net.approvals.message == "не надо" && s.approvals.isEmpty)
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.answer("0000000000000000", allow: true) }

    let (projects, routes) = try await s.projects()
    #expect(projects == net.tabs.remoteProjects() && routes == net.tabs.remoteRoutes())
    let saved = try await s.sessions(project: projects[0].id)
    #expect(saved.map(\.id) == ["s1", "s2"] && saved[0].branch == "main" && saved[0].tab == "a" && saved[1].elsewhere)
    #expect(try await s.resume(project: projects[0].id, session: saved[0]) == "a")
    await #expect(throws: RemoteMacError.refused("live")) { try await s.resume(project: projects[0].id, session: saved[1]) }
    #expect(try await s.open(project: projects[0].id, agent: "claude", text: "начни", route: .proxy("work")) == "new")
    #expect(net.tabs.openedVia == .some("work"))
    #expect(try await s.prompts("a") == ["второй", "первый"])
    #expect(try await s.commands("a") == [RemoteCommand(name: "compact", description: "Summarize", source: "builtin")])
    try await s.close("new")
    #expect(!net.tabs.tabs.contains { $0.id == "new" })

    s.stop()
    #expect(s.connection == .paused && net.live.isEmpty && net.host.liveCount == 0)
    await #expect(throws: RemoteMacError.closed(0)) { try await s.screen("a") }
}

@MainActor
@Test func remoteMacShowsSubtasksAndSwitchesTabSettings() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    let s = try #require(m.session)

    let agent = try await s.subtask("a", kind: "agent", item: "1")
    #expect(agent.state == "ok" && agent.type == "Explore" && agent.prompt == "найди" && agent.report == "нашел" && agent.calls == 3)
    let shell = try await s.subtask("a", kind: "shell", item: "2")
    #expect(shell.state == "failed" && shell.code == 1 && shell.command == "npm run lint" && shell.output == "ошибка")
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.subtask("a", kind: "shell", item: "9") }
    // остановка: команду сразу, агента просьбой его сессии
    #expect(s.hello.canStopSubtasks)
    let asked = try await [s.stopSubtask("a", kind: "shell", item: "2"), s.stopSubtask("a", kind: "agent", item: "1")]
    #expect(asked == [false, true] && net.tabs.stopCalls == ["shell 2", "agent 1"])
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.stopSubtask("a", kind: "shell", item: "9") }

    // переключатель меняется сразу, не дожидаясь опроса того Mac
    m.perform { try await $0.set("a", awake: true) }
    try await until("не спать") { m.tab?.awake == true }
    #expect(net.tabs.setCalls.last?.1 == true && net.tabs.setCalls.last?.2 == nil && m.failure == nil)
    m.perform { try await $0.set("t", strict: true) }
    try await until("отказ") { m.failure == "read-only" }
    try await s.restart()
    try await until("перезапуск") { net.tabs.restarts == 1 }
}

@MainActor
@Test func remoteMacIconsAreKeptByTheirHash() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    let png = try #require(RemoteIcons.png(NSImage(size: NSSize(width: 8, height: 8), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }))
    let id = RemoteMacIcons.id(png), icons = RemoteMacIcons()
    net.tabs.icons = [id: png, "подмена": png]
    await icons.load("подмена", from: s)
    await icons.load("нет", from: s)
    #expect(icons.images.isEmpty)
    await icons.load(id, from: s)
    #expect(icons.images[id] != nil)
}

/// Временная папка git с одним коммитом.
private func repository(_ files: [String: String]) throws -> String {
    let dir = NSTemporaryDirectory() + "remote-review-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for (name, text) in files { try text.write(toFile: dir + "/" + name, atomically: true, encoding: .utf8) }
    for args in [["init", "-q", "-b", "main"], ["add", "-A"],
                 ["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "one"]] {
        let git = Process()
        git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["-C", dir] + args
        try git.run()
        git.waitUntilExit()
        #expect(git.terminationStatus == 0)
    }
    return dir
}

@MainActor
@Test func remoteMacReviewsWhatTheAgentChanged() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    let dir = try repository(["a.txt": "один\nдва\n", "win.txt": "x\r\ny\r\n"])
    defer { try? FileManager.default.removeItem(atPath: dir) }
    net.tabs.repo = dir
    try "один\n\"2\"\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
    try "x\r\nz\r\n".write(toFile: dir + "/win.txt", atomically: true, encoding: .utf8)
    // дифф длиннее одного сообщения
    let long = (0..<3000).map { "строка номер \($0) / \"текст\"" }
    try long.joined(separator: "\n").appending("\n").write(toFile: dir + "/новый файл.txt", atomically: true, encoding: .utf8)
    try Data(count: RemoteDiff.maxFile + 1).write(to: URL(fileURLWithPath: dir + "/big.bin"))

    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    let s = try #require(m.session)
    #expect(s.hello.canReview)
    let project = net.tabs.remoteProjects()[0].id
    let info = try await s.project(project)
    let there = try await net.tabs.remoteProject(project).get()
    #expect(info == there && info.parallel.first?.tab == "a")

    let model = RemoteReview(.tab("a"), session: s)
    await model.reload()
    let files = try #require(model.changes?.files)
    #expect(model.changes?.branch == "main" && model.changes?.total == 4)
    #expect(Set(files.map(\.id)) == ["a.txt", "win.txt", "новый файл.txt", "big.bin"])
    for f in files { await model.load(f) }
    func lines(_ path: String, _ kind: DiffLine.Kind) -> [String] { model.diffs[path]?.lines.filter { $0.kind == kind }.map(\.text) ?? [] }
    #expect(lines("a.txt", .del) == ["два"] && lines("a.txt", .add) == ["\"2\""])
    #expect(lines("win.txt", .del) == ["y"] && lines("win.txt", .add) == ["z"])
    #expect(lines("новый файл.txt", .add) == long && model.diffs["новый файл.txt"]?.cut == false)
    #expect(model.diffs["big.bin"]?.cut == true && model.diffs["big.bin"]?.lines.isEmpty == true)

    // файл поменяли: ключ другой, и дифф берется заново; возвращенный файл из списка уходит
    try "три\n".write(toFile: dir + "/a.txt", atomically: true, encoding: .utf8)
    try "x\r\ny\r\n".write(toFile: dir + "/win.txt", atomically: true, encoding: .utf8)
    await model.reload()
    #expect(model.diffs["win.txt"] == nil)
    await model.load(try #require(model.changes?.files.first { $0.id == "a.txt" }))
    #expect(lines("a.txt", .add) == ["три"])

    // дифф, который не пришел, виден как неудача, а не как вечная загрузка
    let lost = RemoteChanges.File(change: GitChange(path: "нет такого.txt", code: " M"), key: "k")
    await model.load(lost)
    #expect(model.failed == [lost.id] && model.diffs[lost.id] == nil)

    // путь не из списка изменений ничего не открывает
    for path in ["../secret", "/etc/hosts", "win.txt"] {
        await #expect(throws: RemoteMacError.refused("gone")) { try await s.diff(.tab("a"), path: path) }
    }
    net.tabs.repo = NSTemporaryDirectory()
    await model.reload()
    #expect(model.error == "no-git")
}

@MainActor
@Test func remoteMacRunsParallelTasks() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    let s = try #require(m.session), project = net.tabs.remoteProjects()[0].id
    #expect(s.hello.canParallel)
    #expect(try await s.parallel(.init(project: project, text: "без git")) == .reason("not a git repository"))
    let task = RemoteParallelTask(project: project, text: "тесты", via: "", from: "a", fork: true)
    let opened = try await s.parallel(task)
    #expect(opened == .tab("par") && net.tabs.parallel == [task])
    // новая вкладка приходит сразу, а не со следующим опросом
    m.opened("par")
    try await until("вкладка задачи") { m.selected == "par" && m.tab?.parent == "a" }
    #expect(try await s.openParallel(project: project, branch: "par/x", agent: "claude") == .tab("a"))
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.openParallel(project: project, branch: "par/нет", agent: "claude") }

    let model = RemoteReview(.project(project), session: s)
    await model.loadInfo()
    try await model.finish("par/x", "pr", force: false)
    #expect(model.finishing)
    await model.loadRuns()
    #expect(model.runs["par/x"]?.text == "Запушил" && model.finishing)
    net.tabs.runs[0].phase = "failed"
    net.tabs.runs[0].text = "CI упал"
    await model.loadRuns()
    #expect(!model.finishing && model.runs["par/x"]?.text == "CI упал")
    try await model.finish("par/x", "drop", force: true)
    await #expect(throws: RemoteMacError.refused("running")) { try await model.finish("par/live", "merge", force: false) }
    #expect(net.tabs.finished == ["pr par/x", "drop par/x force"] && model.runs["par/live"] == nil)
}

@MainActor
@Test func remoteMacSearchesConversations() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    let s = try #require(m.session)
    #expect(s.hello.canSearch)
    let found = try await s.search("таймаут")
    let there = try await net.tabs.remoteSearch("таймаут").get()
    #expect(found == there && found.items.first?.tab == "a" && !found.exact)
    let transcript = try await s.read("0c1d2e3f-4a5b"), same = try await net.tabs.remoteRead("0c1d2e3f-4a5b").get()
    #expect(transcript == same)
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.read("ffffffff-4a5b") }
    // похожее на ключ или путь до agentmeister не доходит
    for bad in ["--all", "../../etc/passwd", "", "a"] { await #expect(throws: RemoteMacError.refused("bad-request")) { try await s.read(bad) } }
    await #expect(throws: RemoteMacError.refused("bad-text")) { try await s.search(String(repeating: "x", count: 201)) }

    // дописали слово: прошлый поиск на том Mac снимается
    net.tabs.slowSearch = true
    let old = Task { try await s.search("веб") }
    try await until("первый поиск") { net.tabs.searched.last == "веб" }
    net.tabs.slowSearch = false
    #expect(try await s.search("вебхук").items.first?.hits.first?.text == "вебхук")
    await #expect(throws: RemoteMacError.refused("failed")) { try await old.value }
    #expect(net.tabs.cancelled == ["веб"])

    m.askSearch("вебхук")
    #expect(m.showSearch && m.sheetOpen && m.searchQuery == "вебхук")
}

@Test func hiddenConversationStaysHiddenAfterItsTabCloses() {
    func tab(_ id: String, _ session: String?) -> RemoteHidden.Tab { .init(id: id, session: session) }
    var h = RemoteHidden()
    h.sync([tab("A", "s1")])
    #expect(h == RemoteHidden())
    h.set("A", true, open: [tab("A", "s1"), tab("B", "s2")])
    // после /clear у вкладки новая сессия, прежняя остается скрытой
    h.sync([tab("A", "s3"), tab("B", "s2")])
    #expect(Set(h.sessions.keys) == ["s1", "s3"])
    // вкладку закрыли, потом скрыли и показали другую
    h.sync([tab("B", "s2")])
    h.set("B", true, open: [tab("B", "s2")])
    h.set("B", false, open: [tab("B", "s2")])
    #expect(Set(h.sessions.keys) == ["s1", "s3"] && h.tabs.isEmpty)
    // продолжили в новой вкладке: скрыта и она, пока не покажут
    let open = [tab("B", "s2"), tab("C", "s3")]
    h.sync(open)
    #expect(h.tabs == ["C"])
    h.set("C", false, open: open)
    h.sync(open)
    #expect(h.tabs.isEmpty && Set(h.sessions.keys) == ["s1"])
}

@Test func showingAResumedConversationIsNotUndoneByItsOldTab() {
    // завершенная вкладка A осталась в ряду, сессию продолжили в B
    let open = [RemoteHidden.Tab(id: "A", session: "s"), RemoteHidden.Tab(id: "B", session: "s")]
    var h = RemoteHidden(tabs: ["A"], sessions: ["s": "A"])
    h.sync(open)
    #expect(h.tabs == ["A", "B"])
    h.set("B", false, open: open)
    h.sync(open)
    #expect(h == RemoteHidden())
}

@Test func remoteSearchFitsIntoOneMessage() throws {
    let long = RemoteFound(id: "x", title: "\"т\"", agent: "claude", folder: "f", at: 0, count: 1, hits: [.init(role: "user", text: String(repeating: "\\ж", count: 4000))])
    let fit = RemoteSearchResults(items: Array(repeating: long, count: 30)).fit()
    #expect(!fit.items.isEmpty && fit.items.count < 30)
    #expect(try JSONSerialization.data(withJSONObject: fit.json).count < 60_000)
    let t = RemoteTranscript(title: "", total: 30, messages: (0..<30).map { .init(n: $0, role: "user", at: nil, text: String(repeating: "\n", count: 700)) }).fit()
    // остаются последние
    #expect(t.messages.last?.n == 29 && t.messages.count < 30)
    #expect(try JSONSerialization.data(withJSONObject: t.json).count < 60_000)
}

@Test func parallelFinishKeepsTheBranchAnArgument() {
    #expect(ParallelFinish.args("drop", branch: "par/x", path: "/p", force: true) == ["parallel", "drop", "par/x", "-p", "/p", "--force"])
    #expect(ParallelFinish.matches(["parallel", "drop", "par/x", "-p", "/p", "--force"], path: "/p", branch: "par/x"))
    // подготовка новой задачи той же формы завершением не считается
    #expect(!ParallelFinish.matches(["parallel", "par/x", "-p", "/p", "--prepare"], path: "/p"))
    #expect(!ParallelFinish.matches(["parallel", "pr", "par/x", "-p", "/q"], path: "/p", branch: "par/x"))
    for bad in ["", "--force", "-p", "a b", "a\nb"] { #expect(!ParallelFinish.valid(bad), "\(bad)") }
    #expect(ParallelFinish.valid("parallel/fix-login"))
}

@MainActor
@Test func remoteReviewCoversTheTabAndGivesWayToIt() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    m.review = .project("p")
    #expect(!m.canFind && m.disabled(.translateInput))
    // список вкладок меняется сам, экран проекта от этого не закрывается
    net.tabs.tabs.append(RemoteTab(id: "b", title: "", project: "ledger", agent: "claude", status: "idle", direct: false,
                                   subscription: nil, exit: nil, strict: false, readOnly: false))
    net.host.refreshTabs()
    try await until("новая вкладка") { m.session?.tabs.count == 3 }
    #expect(m.review == .project("p"))
    // ⌘W закрывает его, а не агента под ним
    #expect(m.run(.closeTab) && m.review == nil && m.closing == nil)
    m.review = .tab("b")
    m.select("a")
    #expect(m.review == nil)
    m.review = .tab("b")
    net.tabs.tabs.removeAll { $0.id == "b" }
    net.host.refreshTabs()
    try await until("экран закрытой вкладки") { m.review == nil }
}

@MainActor
@Test func remoteMacReconnectsWithoutAskingAgain() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    net.approvals.list = [approval("0123456789abcdef")]
    s.start()
    try await until("связь") { s.connection == .online }

    // Mac пропал: список вкладок остается на экране, запросы разрешения нет
    net.up = false
    net.drop(4404)
    try await until("нет доступа") { if case .offline(_, true) = s.connection { return true } else { return false } }
    #expect(!s.tabs.isEmpty && s.approvals.isEmpty)
    net.tabs.tabs.removeLast()
    net.up = true
    try await until("связь вернулась") { s.connection == .online }
    #expect(s.tabs.map(\.id) == ["a"] && s.approvals.count == 1)
    #expect(keys.asked == 1)
    #expect((1...8).map(RemoteMacSession.backoff) == [1, 2, 4, 8, 16, 30, 30, 30])

    // на том Mac доступ отозвали
    net.host.update(phones: [])
    try await until("отозван") { if case .offline(_, true) = s.connection { return true } else { return false } }
    s.stop()
}

@MainActor
@Test func remoteMacTellsASilentMacFromALostNetwork() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    s.start()
    try await until("связь") { s.connection == .online }
    // канал открыт, а тот Mac молчит: ретранслятор ни при чем
    net.mute = true
    s.networkChanged()
    try await until("молчит") { if case .offline(_, true) = s.connection { return true } else { return false } }
    net.mute = false
    // паузу между попытками не ждем
    s.networkChanged()
    try await until("вернулся") { s.connection == .online }
    // нет самого ретранслятора
    net.refuse = 0
    net.drop()
    try await until("сети нет") { if case .offline(_, false) = s.connection { return true } else { return false } }
    s.stop()
}

@MainActor
@Test func remoteMacShowsHowFarTheConnectionGot() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    var steps: [RemoteMacSession.Step] = []
    let sink = s.$step.removeDuplicates().sink { steps.append($0) }
    defer { sink.cancel() }
    s.start()
    try await until("связь") { s.connection == .online }
    #expect(steps == [.key, .relay, .mac, .tabs])
    s.stop()

    func path(_ c: RemoteMacSession.Connection, _ step: RemoteMacSession.Step = .key, network: Bool = true) -> [String] {
        let p = RemotePath(c, step: step, network: network)
        return ["\(p.here)", "\(p.toRelay)", "\(p.relay)", "\(p.toMac)", "\(p.there)"]
    }
    #expect(path(.connecting) == ["on", "off", "off", "off", "off"])
    #expect(path(.connecting, .relay) == ["on", "running", "waiting", "off", "off"])
    #expect(path(.connecting, .mac) == ["on", "on", "on", "running", "waiting"])
    #expect(path(.connecting, .tabs) == ["on", "on", "on", "on", "on"])
    // шаг прошлой попытки на обрыв не влияет
    #expect(path(.offline(retryIn: 3, noAccess: true), .tabs) == ["on", "on", "on", "broken", "off"])
    #expect(path(.offline(retryIn: 3, noAccess: false), .mac) == ["on", "broken", "off", "off", "off"])
    #expect(path(.connecting, .mac, network: false) == ["trouble", "off", "off", "off", "off"])
}

@MainActor
@Test func networkWatchReportsOnlyRealChanges() async throws {
    let w = NetworkWatch()
    var count = 0
    let sink = w.changed.sink { count += 1 }
    defer { sink.cancel() }
    w.update(up: true, look: "en0")
    w.update(up: true, look: "en0")
    w.update(up: false, look: "")
    #expect(!w.online)
    try await Task.sleep(for: .seconds(1.2))
    #expect(count == 0)  // первый ответ и пропажа сети это не повод подключаться
    w.update(up: true, look: "en0")
    w.update(up: true, look: "en0,utun4")
    #expect(w.online)
    // очередь главного потока делят все тесты: ждем событие, а потом смотрим, что второго нет
    for _ in 0..<100 where count == 0 { try await Task.sleep(for: .milliseconds(100)) }
    try await Task.sleep(for: .seconds(0.3))
    #expect(count == 1)  // два изменения подряд это одно
}

@MainActor
@Test func remoteMacSendsAPromptOnceEvenIfTheAnswerIsLost() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    s.start()
    try await until("связь") { s.connection == .online }
    net.mute = true
    let sending = Task { try await s.send("a", text: "закоммить") }
    try await until("запрос дошел") { net.tabs.typed.count == 1 }
    net.mute = false
    net.drop()
    try await sending.value
    #expect(net.tabs.typed.count == 1 && net.dials == 3)
    s.stop()
}

@MainActor
@Test func remoteMacTakesAnUnchangedScreenOnce() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    s.start()
    try await until("связь") { s.connection == .online }
    let first = try await s.screen("a")
    net.bytes = 0
    #expect(try await s.screen("a") == first && net.bytes < 600)
    net.tabs.draft = "черновик"
    #expect(try await s.screen("a").draft == "черновик" && net.bytes > 20_000)
    s.stop()
}

/// Обе попытки остались без ответа, и человек нажимает «Отправить» или «Открыть» еще раз: это та же просьба.
@MainActor
@Test func remoteMacPressedAgainWithoutAnAnswerAsksTheSameThing() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let s = session(net, mac, keys, .init(request: 0.15, online: 5, heartbeat: 60, second: 0.01))
    s.start()
    try await until("связь") { s.connection == .online }
    let project = RemoteProject.id("/Users/x/ledger"), tabs = net.tabs.tabs.count
    net.mute = true
    await #expect(throws: RemoteMacError.self) { try await s.send("a", text: "закоммить") }
    await #expect(throws: RemoteMacError.self) { _ = try await s.open(project: project, agent: "claude", text: "тесты") }
    #expect(net.tabs.typed.count == 1 && net.tabs.tabs.count == tabs + 1)
    // пропавшие ответы сбили счет сообщений: такой канал дальше не живет, просьбу повторяет уже новый
    let dials = net.dials
    net.mute = false
    net.drop()
    try await until("новая связь") { net.dials > dials && s.connection == .online }
    try await s.send("a", text: "закоммить")
    #expect(try await s.open(project: project, agent: "claude", text: "тесты") == "new")
    #expect(net.tabs.typed.count == 1 && net.tabs.tabs.count == tabs + 1)
    // ответ пришел: дальше это новая просьба, даже с тем же текстом
    try await s.send("a", text: "закоммить")
    _ = try await s.open(project: project, agent: "claude", text: "тесты")
    #expect(net.tabs.typed.count == 2 && net.tabs.tabs.count == tabs + 2)

    // ответа не было, а поле стерли и набрали то же самое: это новый запрос. Черновик другой вкладки ничего не меняет
    net.mute = true
    await #expect(throws: RemoteMacError.self) { try await s.send("a", text: "продолжай") }
    #expect(net.tabs.typed.count == 3)
    let before = net.dials
    net.mute = false
    net.drop()
    try await until("связь снова") { net.dials > before && s.connection == .online }
    s.draftEdited("b")
    #expect(s.unanswered.count == 1)
    s.draftEdited("a")
    try await s.send("a", text: "продолжай")
    #expect(net.tabs.typed.count == 4)
    s.stop()
}

@MainActor
@Test func remoteMacNoticesADeadConnection() async throws {
    let net = Net(), keys = FakeKeys()
    let s = session(net, try await paired(net, keys), keys, .init(request: 0.2, online: 5, heartbeat: 0.05, second: 0.01))
    s.start()
    try await until("связь") { s.connection == .online }
    try await Task.sleep(for: .milliseconds(300))
    #expect(s.connection == .online && net.dials == 2)  // проверки проходят, канал тот же
    net.mute = true
    try await until("обрыв замечен") { s.connection != .online }
    net.mute = false
    try await until("связь вернулась") { s.connection == .online }
    s.stop()
}

@MainActor
@Test func remoteMacAsksForTouchIDAgainOnlyAfterLock() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys), s = session(net, mac, keys)
    s.start()
    try await until("связь") { s.connection == .online }
    s.stop()
    s.start()
    try await until("связь") { s.connection == .online }
    #expect(keys.asked == 1)
    s.lock()
    #expect(s.connection == .locked && net.live.isEmpty)
    keys.refuse = true
    s.start()
    try await until("отказ") { s.connection == .locked && keys.asked == 2 }
    let dials = net.dials
    try await Task.sleep(for: .milliseconds(50))
    #expect(net.dials == dials && keys.asked == 2)  // сам больше не спрашивает
    keys.refuse = false
    s.start()
    try await until("связь") { s.connection == .online }
    s.stop()

    var foreign = mac
    foreign.key.data = "AAAA"
    let lost = session(net, foreign, keys)
    lost.start()
    try await until("ключ чужой") { lost.connection == .keyLost }
}

@MainActor
@Test func remoteMacWorksWithAMacThatHasNoApprovals() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    net.host.approvals = nil  // на запрос approvals ответит unsupported
    s.start()
    try await until("связь") { s.connection == .online }
    #expect(s.approvals.isEmpty && s.tabs.count == 2)
    s.stop()
}

// MARK: записи и разбор

@Test func remoteMacStoreKeepsAListAndNeverOverwritesABrokenFile() throws {
    let dir = NSTemporaryDirectory() + "remote-mac-" + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let store = RemoteMacStore(dir: dir), file = dir + "/macs.json"
    func mac(_ box: String, _ name: String) -> RemoteMac {
        RemoteMac(name: name, relay: "https://relay.example", mailbox: box, macKey: "k", token: "t", phoneId: "p", pairedAt: 1,
                  key: .init(kind: "enclave", data: "d"))
    }
    #expect(try store.load().isEmpty)
    try store.put(mac("one", "Mac mini"))
    try store.put(mac("two", "MacBook"))
    try store.put(mac("one", "Mac Studio"))
    #expect(try store.load().map(\.name) == ["Mac Studio", "MacBook"])
    #expect(try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int == 0o600)
    #expect(try FileManager.default.attributesOfItem(atPath: dir)[.posixPermissions] as? Int == 0o700)
    try store.forget("one")
    #expect(try store.load().map(\.id) == ["two"])

    try Data("{".utf8).write(to: URL(fileURLWithPath: file))
    #expect(throws: (any Error).self) { try store.put(mac("three", "x")) }
    #expect(try String(contentsOfFile: file, encoding: .utf8) == "{")
}

/// Сопрягли заново: ключ, токен и phoneId новые, а имя и выключенные уведомления остались, как их поставил человек.
@MainActor
@Test func pairingAgainKeepsTheNameAndTheMutedAlerts() async throws {
    let rig = try await AlertRig(), m = rig.mode
    defer { rig.end() }
    try m.rename(rig.mac, to: "Студия")
    m.setAlerts(rig.mac, on: false)
    let again = try await paired(rig.net, rig.keys)
    #expect(again.id == rig.mac.id && again.phoneId != rig.mac.phoneId && again.name != "Студия" && again.alertsOn)
    try m.save(again)
    let saved = try #require(m.macs.first)
    #expect(m.macs.count == 1 && saved.name == "Студия" && !saved.alertsOn)
    #expect(saved.phoneId == again.phoneId && saved.key == again.key && saved.token == again.token)
    m.enter(again)
    #expect(m.mac?.name == "Студия")
    // дальше это обычная запись: имя и уведомления меняются
    try m.rename(saved, to: "Mac mini")
    m.setAlerts(saved, on: true)
    #expect(m.macs.first?.name == "Mac mini" && m.macs.first?.alertsOn == true && m.mac?.name == "Mac mini")
}

private func wire(_ o: [String: Any]) throws -> [String: Any] {
    try JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: o)) as! [String: Any]
}

@Test func remoteMacReadsBackWhatTheOtherMacSends() throws {
    var tab = RemoteTab(id: "a", title: "T", project: "p", agent: "codex", status: "idle", direct: true, subscription: "s", exit: "SE",
                        strict: true, readOnly: false)
    (tab.icon, tab.parent, tab.cascade, tab.awake, tab.canStrict, tab.working) = ("i", "b", true, true, true, 3)
    tab.ring = [.init(id: "x", state: "done")]
    #expect(RemoteTab(wire: try wire(tab.json)) == tab)

    let card = RemoteCard(tag: "Heads up", headline: "h", detail: "d", options: [.init(key: "1", label: "Learn more")])
    #expect(RemoteCard(wire: try wire(card.json)) == card)
    let choice = RemoteChoice(kind: "survey", title: "t", question: "q", options: [.init(key: "0", label: "Dismiss"), .init(key: "1", label: "Bad")])
    #expect(RemoteChoice(wire: try wire(choice.json)) == choice)
    let meter = RemoteMeter(context: .init(used: 10, size: 200), limits: [.init(kind: "five_hour", used: 42.5, resets: 9)])
    #expect(RemoteMeter(wire: try wire(meter.json)) == meter)
    let sub = RemoteSubtasks(tabs: [.init(id: "1", title: "t", branch: "par/x", running: true, status: "busy")],
                             agents: [.init(id: "2", text: "a", type: "Explore", done: false, at: 7)],
                             shells: [.init(id: "3", text: "s", command: "make", state: "failed", code: 2, at: 8)])
    #expect(RemoteSubtasks(wire: try wire(sub.json)) == sub)
    // без workflow их списка в ответе нет, как у старых версий
    #expect(sub.json["flows"] == nil)
    let flows = RemoteSubtasks(agents: [.init(id: "2", text: "build:x", type: "review", done: false, at: 7, flow: "wf_1", phase: "Build")],
                               flows: [.init(id: "wf_1", name: "review", done: 3, total: 9, at: 5, state: .running)])
    #expect(RemoteSubtasks(wire: try wire(flows.json)) == flows)
}

@Test func remoteMacSurvivesMalformedScreens() throws {
    let s = RemoteScreen(wire: try wire([
        "lines": ["привет", "🙂"],
        // за краем строки, отрицательное начало, переполнение, не массив: остается один отрезок
        "runs": [[[0, 6, "a2", 1], [4, 9, "", 0], [-1, 2, "", 0], [1, Int.max, "", 0], "x"]],
        "rows": [1], "fills": ["#101010", ""], "cols": 1, "card": ["tag": "x"], "choice": ["question": "q", "options": [["key": "12"]]],
        "prompts": [[5, "да"], [6], "x"], "meter": ["limits": [["kind": "year", "used": 5]]],
    ]))
    #expect(s.runs == [[.init(start: 0, length: 6, color: "a2", flags: 1)], []])
    #expect(s.rows.isEmpty && s.fills == ["#101010", nil] && s.cols == nil && s.card == nil && s.choice == nil && s.meter == nil)
    #expect(s.prompts == [PromptMark(row: 5, text: "да")])
    // вкладка без readOnly считается закрытой для ввода
    #expect(RemoteTab(wire: ["id": "a"])?.readOnly == true && RemoteTab(wire: ["title": "x"]) == nil)
}

// MARK: настоящий ретранслятор

/// Mac за настоящим ретранслятором: RemoteHost и простое соединение вместо RemoteBridge, который требует https.
@MainActor
private final class RealHost {
    let task: URLSessionWebSocketTask
    private(set) var host: RemoteHost!
    private(set) var states: [RemotePairing] = []
    private(set) var ready = false
    let tabs = FakeTabs()

    init(port: Int, admin: String, phones: [RemoteStore.Phone] = [], key: SoftwareNoiseKey) {
        task = URLSession(configuration: .ephemeral).webSocketTask(with: URL(string: "ws://127.0.0.1:\(port)/v1/mailbox/\(box)/host")!)
        let task = self.task
        host = RemoteHost(macKey: key, mailbox: box, relayURL: "https://relay.example", pageURL: "https://phone.example",
                          phones: phones) { task.send(.data($0)) { _ in } }
        host.source = tabs
        host.onPairing = { [unowned self] in self.states.append($0) }
        task.resume()
        task.send(.string(#"{"admin":"\#(admin)"}"#)) { _ in }
        Task { [weak self] in
            while case .data(let d)? = try? await task.receive() {
                guard let self else { return }
                if d.first == RelayFrame.ready { self.host.ready(); self.ready = true } else { self.host.receive(d) }
            }
        }
    }
}

@MainActor
@Test func remoteMacWorksThroughTheRealRelay() async throws {
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("remote/relay/relay.py").path
    let dir = NSTemporaryDirectory() + "remote-mac-relay-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let admin = Data.random(32).b64u, port = Int.random(in: 20_000...50_000)
    FileManager.default.createFile(atPath: dir + "/admin", contents: Data(admin.utf8), attributes: [.posixPermissions: 0o600])
    let relay = Process(), errors = Pipe()
    relay.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    relay.arguments = [script, "--listen", "127.0.0.1:\(port)", "--admin-token-file", dir + "/admin"]
    relay.standardError = errors
    try relay.run()
    defer { relay.terminate() }
    // первая строка означает, что порт уже слушают
    _ = await Task.detached { errors.fileHandleForReading.availableData }.value

    let key = SoftwareNoiseKey(), far = RealHost(port: port, admin: admin, key: key)
    defer { far.task.cancel() }
    try await until("Mac в сети") { far.ready }
    let dial: RelayDialer = { url in URLRelaySocket(URL(string: "ws://127.0.0.1:\(port)\(url.path)")!) }
    let keys = FakeKeys(), saved = Saved()
    let p = RemoteMacPairing(keys: keys, dial: dial, save: { saved.macs.append($0) }, ownMailbox: { nil })
    far.host.startPairing()
    guard case .waiting(let link, _) = far.states.last else { Issue.record("нет кода"); return }
    p.start(link)
    // код виден раньше, чем Mac получил hello: цифры он спрашивает только после него
    try await until("Mac ждет цифры") { if case .confirm = far.states.last { return sas(p) != nil } else { return false } }
    far.host.confirm(code: sas(p)!)
    try await until("сопряжение") { !saved.macs.isEmpty }
    p.start(link)
    try await until("код одноразовый") { p.step == .failed(.codeRejected) }

    let s = RemoteMacSession(saved.macs[0], keys: keys, dial: dial, timing: .fast)
    s.start()
    try await until("связь") { s.connection == .online }
    #expect(try await s.screen("a").lines.last == "строка 3999")
    try await s.send("a", text: "привет")
    #expect(far.tabs.typed.map(\.1) == ["привет"])
    far.host.update(phones: [])
    try await until("отозван") { if case .offline(_, true) = s.connection { return true } else { return false } }
    s.stop()
}

// MARK: режим окна

@MainActor
private func mode(_ net: Net, _ keys: FakeKeys) -> RemoteMacMode {
    RemoteMacMode(store: RemoteMacStore(dir: NSTemporaryDirectory() + "remote-mac-mode-" + UUID().uuidString), keys: keys,
                  dial: { net.dial($0) }, now: { net.t })
}

// MARK: уведомления

private let tabA = "5F0C7A52-3B1E-4C4E-9B5A-2D9F1C0E7A11", tabB = "6F0C7A52-3B1E-4C4E-9B5A-2D9F1C0E7A12"

/// Режим с сохраненным Mac и баннерами, которые складываются в список.
@MainActor
private final class AlertRig {
    let net = Net(), keys = FakeKeys()
    let mode: RemoteMacMode
    let mac: RemoteMac
    var shown: [RemoteMacAlert] = []

    init() async throws {
        let net = self.net
        net.tabs.tabs = [(tabA, "idle"), (tabB, "busy")].map { id, status in
            RemoteTab(id: id, title: "Вебхуки", project: "ledger", agent: "claude", status: status, direct: false,
                      subscription: nil, exit: "KZ", strict: false, readOnly: false)
        }
        mode = RemoteMacMode(store: RemoteMacStore(dir: NSTemporaryDirectory() + "remote-mac-alerts-" + UUID().uuidString), keys: keys,
                             dial: { net.dial($0) }, now: { net.t }, defaults: UserDefaults(suiteName: "alerts-" + UUID().uuidString)!, timing: .fast)
        mac = try await paired(net, keys)
        mode.windowFront = { false }
        mode.alerts.show = { [unowned self] _, alert in self.shown.append(alert) }
        try mode.save(mac)
    }

    /// Первый переход к Mac отдает ему ключ уведомлений, потом окно возвращается.
    func visit() async throws {
        mode.enter(mac)
        try await until("ключ уведомлений") { mode.macs.first?.alertKey != nil && net.phones.first?.alertPub != nil }
        mode.leave()
        try await listening()
    }

    func listening() async throws { try await until("канал уведомлений") { mode.alerts.states[mac.id] == .listening } }

    func event(_ kind: String, _ tab: String, after: Double, rid: String? = nil) -> RemotePushEvent {
        RemotePushEvent(kind: kind, tab: tab, title: "Вебхуки", project: "ledger", text: "текст", at: net.t.timeIntervalSince1970 + after,
                        rid: rid, took: 90)
    }

    func end() { try? mode.forget(mac) }
}

/// «Смотреть и отвечать»: листы, которые кончились бы отказом, не открываются ни кнопкой, ни сочетанием.
@MainActor
@Test func remoteMacAtTheAnswerLevelOffersNoManagement() async throws {
    let rig = try await AlertRig(), net = rig.net, m = rig.mode
    defer { rig.end() }
    net.host.update(phones: net.phones.map { var p = $0; p.access = "answer"; return p })
    m.enter(rig.mac)
    try await until("вкладки") { m.connected && m.selected != nil }
    let hello = try #require(m.session?.hello)
    #expect(!hello.canManage && !hello.canParallel && !hello.canRestart && hello.canReview)
    m.askNewSession()
    m.askBrowser()
    #expect(!m.showNewSession && !m.showBrowser && [.newSession, .newTab, .closeTab, .browser].allSatisfy(m.disabled) && !m.disabled(.palette))
    net.host.update(phones: net.phones.map { var p = $0; p.access = nil; return p })
    try await until("права вернули") { m.connected && m.session?.hello.canManage == true }
    m.askNewSession()
    #expect(m.showNewSession && !m.disabled(.closeTab))
}

/// Тот Mac оставил этому только уведомления: окно говорит об этом и не долбится, а уведомления приходят.
@MainActor
@Test func remoteMacThatAllowsOnlyAlertsSaysSo() async throws {
    let rig = try await AlertRig(), net = rig.net, m = rig.mode
    defer { rig.end() }
    var limited = net.phones
    limited[0].access = "alerts"
    net.host.update(phones: limited)
    m.enter(rig.mac)
    try await until("только уведомления") { m.session?.connection == .alertsOnly }
    // ключ уведомлений ушел до того, как канал закрыли, и свой канал для них открылся
    #expect(m.macs.first?.alertKey != nil && net.phones.first?.alertPub != nil)
    try await rig.listening()
    let dials = net.dials
    net.host.alert(rig.event("done", tabA, after: 1))
    try await until("баннер") { rig.shown.count == 1 }
    #expect(m.active && m.session?.shownTabs.isEmpty == true && net.dials == dials && net.host.liveCount == 0)

    // права вернули: «Повторить» открывает вкладки
    limited = net.phones
    limited[0].access = nil
    net.host.update(phones: limited)
    m.session?.start()
    try await until("вкладки") { m.connected && m.selected != nil }
    #expect(m.alerts.states.isEmpty && m.alerts.unseen.isEmpty)
    // и забрали посреди сеанса: старый список вкладок уходит с экрана
    net.host.update(phones: net.phones.map { var p = $0; p.access = "alerts"; return p })
    try await until("снова только уведомления") { m.session?.connection == .alertsOnly }
    #expect(m.session?.shownTabs.isEmpty == true && !m.connected)
}

@MainActor
@Test func remoteAlertsComeWhileTheWindowShowsThisMac() async throws {
    let rig = try await AlertRig(), net = rig.net, m = rig.mode
    defer { rig.end() }
    #expect(m.alerts.states.isEmpty)  // до первого перехода тот Mac ключа не знает
    try await rig.visit()
    // ключ канала заперт, Touch ID второй раз не спрашивали, а «на связи» на том Mac пусто
    let asked = rig.keys.asked
    #expect(net.host.liveCount == 0 && net.live.count == 1)

    net.host.alert(rig.event("done", tabA, after: 1))
    try await until("баннер") { rig.shown.count == 1 }
    #expect(rig.shown[0].kind == "done" && rig.shown[0].tab == tabA && rig.shown[0].took == 90 && rig.shown[0].project == "ledger")
    #expect(m.alerts.unseen == [rig.mac.id] && rig.keys.asked == asked)
    // тот же вид по той же вкладке чаще раза в минуту не приходит
    net.host.alert(rig.event("done", tabA, after: 20))
    net.host.alert(rig.event("waiting", tabB, after: 21))
    try await until("второй баннер") { rig.shown.count == 2 }
    #expect(rig.shown.map(\.kind) == ["done", "waiting"])

    // нажатие на баннер: в ссылке id строчными. Канал уведомлений закрыт, событие идет по каналу окна
    m.open(phoneId: rig.mac.phoneId, tab: tabB.lowercased())
    try await until("вкладка из баннера") { m.connected && m.selected == tabB }
    #expect(m.alerts.unseen.isEmpty && m.alerts.states.isEmpty && net.live.count == 1 && net.host.liveCount == 1)
    // имя меняется посреди сеанса, канал при этом живет
    try m.rename(rig.mac, to: " Рабочий ")
    #expect(m.macs[0].name == "Рабочий" && m.mac?.name == "Рабочий" && m.connected)
    m.windowFront = { true }
    net.host.alert(rig.event("waiting", tabB, after: 100))  // эта вкладка перед глазами
    net.host.alert(rig.event("waiting", tabA, after: 101))
    try await until("баннер о другой вкладке") { rig.shown.count == 3 }
    #expect(rig.shown[2].tab == tabA)

    // экран заблокировали: окно заперто, а уведомления идут
    m.screenLocked()
    try await rig.listening()
    net.host.alert(rig.event("approval", tabB, after: 102, rid: "0123456789abcdef"))
    try await until("баннер на заблокированном экране") { rig.shown.count == 4 }
    #expect(rig.keys.asked == asked + 1)
}

/// Ключ уведомлений лежит без Touch ID, поэтому открыть им что-нибудь, кроме событий, нельзя.
@MainActor
@Test func remoteAlertKeyOpensNothingButAlerts() async throws {
    let rig = try await AlertRig(), net = rig.net
    defer { rig.end() }
    try await rig.visit()
    let stored = try #require(rig.mode.macs.first?.alertKey)
    rig.mode.alerts.sync([], busy: nil)  // свой канал закрыть: второй с тем же ключом вытеснил бы этот
    var seen: [String] = []
    let link = try await RemoteMacLink.connect(rig.mac, key: try rig.keys.open(stored), dial: { net.dial($0) }, now: { net.t }) {
        seen.append($0["t"] as? String ?? "")
    }
    net.approvals.list = [approval("0123456789abcdef")]
    let typed = net.tabs.typed.count, phone = net.phones
    for type in ["tabs", "screen", "send", "key", "file", "approvals", "approval", "new", "close", "projects", "sessions", "history", "commands",
                 "notes", "notes-read", "subtask-stop", "translate", "queue-edit", "models", "model-set", "effort-set", "restart", "push", "alerts", "rekey", "unpair", "web-open", "choice-key", "card-key"] {
        await #expect(throws: RemoteMacError.refused("not-allowed"), "\(type)") {
            try await link.request(type, ["tab": tabA, "text": "ls", "key": "enter", "rid": "0123456789abcdef", "decision": "allow", "pub": "", "token": ""])
        }
    }
    #expect(net.tabs.typed.count == typed && net.approvals.answered.isEmpty && net.phones == phone)
    // и вкладки по нему сами не приходят
    net.tabs.tabs[0].status = "busy"
    net.host.refreshTabs()
    net.host.approvalsChanged(added: [approval("fedcba9876543210")], gone: [])
    try await link.request("hello")
    #expect(Set(seen) == ["hello", "error"])
    link.close()
}

@MainActor
@Test func remoteAlertsCatchUpOnWhatStillMatters() async throws {
    let rig = try await AlertRig(), net = rig.net
    defer { rig.end() }
    try await rig.visit()
    net.up = false
    net.drop(4404)
    try await until("нет связи") { rig.mode.alerts.states[rig.mac.id] == .offline(noAccess: true) }
    net.approvals.list = [approval("0123456789abcdef")]
    net.tabs.tabs[0].status = "waiting"
    net.host.alert(rig.event("done", tabA, after: 1))      // потом агент спросил
    net.host.alert(rig.event("waiting", tabA, after: 2))
    net.host.alert(rig.event("done", tabB, after: 3))      // вкладка снова занята
    net.host.alert(rig.event("approval", tabB, after: 4, rid: "0123456789abcdef"))
    net.host.alert(rig.event("approval", tabB, after: 5, rid: "fedcba9876543210"))  // уже ответили
    net.up = true
    try await rig.listening()
    try await until("пропущенное") { rig.shown.count == 2 }
    #expect(rig.shown.map(\.kind) == ["waiting", "approval"])
    // второй раз после обрыва то же самое не приходит
    net.drop()
    try await until("обрыв") { net.live.isEmpty }
    try await until("связь вернулась") { net.live.count == 1 && rig.mode.alerts.states[rig.mac.id] == .listening }
    net.host.alert(rig.event("waiting", tabB, after: 6))
    try await until("новое") { rig.shown.count == 3 }
    #expect(rig.shown.last?.tab == tabB)
}

@MainActor
@Test func remoteAlertsStopWhenTurnedOffForgottenOrRevoked() async throws {
    let rig = try await AlertRig(), net = rig.net, m = rig.mode
    try await rig.visit()
    let key = m.macs[0].alertKey
    m.setAlerts(m.macs[0], on: false)
    // ключ без Touch ID у выключенных уведомлений не остается: здесь сразу, на том Mac с первым переходом
    #expect(m.alerts.states.isEmpty && net.live.isEmpty && !m.macs[0].alertsOn && m.macs[0].alertKey == nil)
    #expect(net.phones.first?.alertPub != nil)
    m.enter(m.macs[0])
    try await until("ключ отозван") { m.connected && net.phones.first?.alertPub == nil }
    // включили и выключили, пока окно там: остается последнее
    m.setAlerts(m.macs[0], on: true)
    m.setAlerts(m.macs[0], on: false)
    m.setAlerts(m.macs[0], on: true)
    try await until("новый ключ") { m.macs[0].alertKey != nil && net.phones.first?.alertPub != nil }
    let fresh = m.macs[0].alertKey
    #expect(fresh != key)
    m.leave()
    try await rig.listening()
    // еще один переход ключ не меняет
    m.enter(m.macs[0])
    try await until("связь") { m.connected }
    m.leave()
    try await rig.listening()
    #expect(m.macs[0].alertKey == fresh)

    net.host.update(phones: [])
    try await until("доступ отозван") { m.alerts.states[rig.mac.id] == .offline(noAccess: true) }
    try m.forget(m.macs[0])
    #expect(m.alerts.states.isEmpty && m.macs.isEmpty)
    #expect((1...9).map(RemoteMacAlerts.backoff) == [1, 2, 4, 8, 16, 32, 64, 120, 120])
}

/// Окно управляет другим Mac, а под ним осталась открытая вкладка этого. Ни одна команда меню до нее не доходит.
@MainActor
@Test func remoteModeKeepsMenuCommandsAwayFromTheHiddenLocalTab() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    // пока окно показывает этот Mac, режим не забирает ничего
    for action in ShortcutAction.allCases { #expect(!m.run(action) && !m.disabled(action)) }
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    // связи еще нет: команды уже не местные
    #expect(m.run(.closeTab) && m.run(.restart) && m.closing == nil)
    try await until("вкладки") { m.connected && m.selected == "a" }
    let same: Set<ShortcutAction> = [.sidebar, .library, .usage, .showApp]
    for action in ShortcutAction.allCases where action != .closeTab && action != .newSession && action != .newTab {
        #expect(m.run(action) == !same.contains(action), "\(action)")
    }
    for action in [ShortcutAction.restart, .newTerminal, .ask, .shot, .editInput] {
        #expect(m.disabled(action), "\(action)")
    }
    m.select("a")
    #expect(m.run(.closeTab) && m.closing?.id == "a")
    m.closing = nil
    // терминал того Mac отсюда не закрыть, и вместо него не закрывается местная вкладка
    m.select("t")
    #expect(m.disabled(.closeTab) && m.run(.closeTab) && m.closing == nil)
    #expect(m.run(.newSession) && m.showNewSession && m.showBrowser)
    #expect(m.showPalette && m.showParallel && m.sheetOpen)
}

@MainActor
@Test func remoteModeAsksAgainOnlyAfterLeavingOrLocking() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    let mac = try await paired(net, keys)
    #expect(keys.asked == 1)
    // сразу после сопряжения второй раз не спрашиваем
    m.enter(mac)
    try await until("связь") { m.connected }
    #expect(keys.asked == 1)
    m.screenLocked()
    #expect(m.session?.connection == .locked && !m.connected && m.session?.shownTabs.isEmpty == true)
    m.session?.start()
    try await until("связь после блокировки") { m.connected }
    #expect(keys.asked == 2)
    m.leave()
    #expect(!m.active && m.selected == nil && m.feed == nil)
    m.enter(mac)
    try await until("связь после входа") { m.connected }
    #expect(keys.asked == 3)
    m.leave()
}

/// «Забыть» убирает этот Mac и на той стороне: по открытой связи сразу, без нее после Touch ID.
@MainActor
@Test func forgettingAMacRemovesThisOneThere() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    var mac = try await paired(net, keys)
    try m.save(mac)
    m.enter(mac)
    try await until("связь") { m.connected }
    #expect(net.phones.count == 1 && m.session?.hello.canUnpair == true)
    #expect(try await m.disconnect(mac))
    #expect(net.phones.isEmpty && m.macs.isEmpty && !m.active)

    mac = try await paired(net, keys)
    try m.save(mac)
    keys.lock()
    let asked = keys.asked
    #expect(try await m.disconnect(mac))
    #expect(keys.asked == asked + 1 && net.phones.isEmpty && m.macs.isEmpty)

    // проверку отменили или тот Mac выключен: здесь он забыт, а там запись осталась, и об этом надо сказать
    mac = try await paired(net, keys)
    try m.save(mac)
    keys.lock()
    keys.refuse = true
    #expect(try await !m.disconnect(mac))
    #expect(net.phones.count == 1 && m.macs.isEmpty)
    keys.refuse = false
    try m.save(mac)
    net.up = false
    #expect(try await !m.disconnect(mac))
    #expect(net.phones.count == 1 && m.macs.isEmpty)
}

@MainActor
@Test func remoteModeMovesToTheNeighbourAndToATabOpenedFromHere() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.selected == "a" }
    m.opened("new")
    #expect(m.selected == "a")
    net.tabs.tabs.append(RemoteTab(id: "new", title: "", project: "ledger", agent: "claude", status: "idle", direct: false,
                                   subscription: nil, exit: nil, strict: false, readOnly: false))
    net.host.refreshTabs()
    try await until("новая вкладка") { m.selected == "new" }
    net.tabs.tabs.removeAll { $0.id == "new" }
    net.host.refreshTabs()
    try await until("соседняя вкладка") { m.selected == "t" }
}

@MainActor
@Test func remoteFeedFollowsScreenEvents() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("экран") { m.feed?.lines.isEmpty == false }
    let feed = try #require(m.feed)
    feed.active = { true }
    feed.poke()
    #expect(net.tabs.outputs.keys.sorted() == ["a"])
    try await Task.sleep(for: .milliseconds(100))
    // вывод пришел с потока терминала: снимок берется сразу, а не через паузу опроса
    let before = net.tabs.screensAsked, hit = try #require(net.tabs.outputs["a"]), start = Date()
    net.tabs.suggestion = "дальше"
    await Task.detached { for _ in 0..<100 { hit() } }.value
    try await until("свежий экран") { feed.screen?.suggestion == "дальше" }
    #expect(Date().timeIntervalSince(start) < RemoteMacFeed.calm)
    // сто кусков вывода это один снимок
    try await Task.sleep(for: .milliseconds(100))
    #expect(net.tabs.screensAsked - before <= 2)
    // перешли к другой вкладке: эту больше не слушаем
    m.select("t")
    try await until("другая вкладка") { net.tabs.outputs.keys.sorted() == ["t"] }
    // связь оборвалась: новый канал просит заново, и вывод снова обновляет экран
    net.drop()
    try await until("обрыв") { !m.connected }
    try await until("снова на связи") { m.connected }
    m.feed?.active = { true }
    m.feed?.poke()
    try await Task.sleep(for: .milliseconds(200))
    net.tabs.suggestion = "после обрыва"
    let again = try #require(net.tabs.outputs["t"]), resumed = Date()
    again()
    try await until("экран после обрыва") { m.feed?.screen?.suggestion == "после обрыва" }
    #expect(Date().timeIntervalSince(resumed) < RemoteMacFeed.calm)
}

/// Настоящий терминал: обработчик вывода срабатывает, когда текст уже на экране.
@MainActor
@Test func terminalOutputReachesTheWatcher() async throws {
    let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    var seen: [String] = []
    let signal = RemoteOutputSignal { seen.append(view.terminalContentSnapshot(region: .viewport).map { RemoteInput.screen($0.rows).lines.joined(separator: "\n") } ?? "") }
    view.setProcessOutputHandler { signal.hit() }
    view.startProcess(executable: "/bin/sh", args: ["-c", "echo первая; read x; echo вторая"])
    try await until("первый вывод") { seen.last?.contains("первая") == true }
    #expect(seen.allSatisfy { !$0.contains("вторая") })
    view.send(txt: "\n")
    try await until("вывод") { seen.last?.contains("вторая") == true }
}

@MainActor
@Test func remoteHostTellsAboutAScreenOnceUntilItIsRead() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let s = session(net, mac, keys)
    var told = 0
    s.onScreen = { if $0 == "a" { told += 1 } }
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    #expect(try await s.watchScreen("a"))
    #expect(try await !s.watchScreen("нет такой"))
    // отказ снял прежнюю подписку, следующий раз просим снова
    #expect(try await s.watchScreen("a"))
    let hit = try #require(net.tabs.outputs["a"])
    hit()
    try await until("сообщение") { told == 1 }
    try await Task.sleep(for: .milliseconds(300))
    hit()
    try await Task.sleep(for: .milliseconds(400))
    // экран еще не взяли: второе сообщение ничего не добавит
    #expect(told == 1)
    _ = try await s.screen("a")
    hit()
    try await until("второе сообщение") { told == 2 }
}

@MainActor
@Test func remoteFeedShowsTheScreenAndReportsARefusal() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("экран") { m.feed?.lines.isEmpty == false }
    let feed = try #require(m.feed)
    // верх экрана тот Mac срезал под предел сообщения, номера строк при этом свои
    let first = try #require(feed.lines.first)
    #expect(first.text == "строка \(first.row - 1000)" && feed.lines.last?.row == 4999 && feed.canLoadEarlier)
    let sent = await feed.act { try await $0.send("a", text: "проверь") }
    #expect(sent && feed.actionError == nil && net.tabs.typed.last?.0 == "a")
    let refused = await feed.act { try await $0.send("t", text: "ls") }
    #expect(!refused && feed.actionError == "read-only" && net.tabs.typed.allSatisfy { $0.0 == "a" })
    // вкладку сменили: прежняя лента больше не опрашивает
    m.select("t")
    #expect(m.feed !== feed && m.feed?.tab == "t")
}

// MARK: поиск и палитра

@MainActor
private func textView(_ text: String) -> NSTextView {
    let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    view.string = text
    return view
}

@MainActor
@Test func remoteFindKeepsItsPlaceWhileTheScreenChanges() {
    let find = RemoteMacFind(), view = textView("send one\nresend two\nSend three\n")
    find.view = view
    find.findTerm = "send"
    find.find(.showFindInterface)
    // начинаем с самого свежего
    #expect(find.findPosition == (3, 3))
    find.findOptions.caseSensitive = true
    find.restartSearch()
    #expect(find.findPosition == (2, 2))
    find.findOptions.wholeWord = true
    find.restartSearch()
    #expect(find.findPosition == (1, 1))
    find.findOptions = .init()
    find.restartSearch()
    find.current(1)

    // сверху пришла история с еще одним совпадением: стоим на том же месте
    let older = "send zero\n"
    view.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: older)
    find.textChanged(end: 0, delta: older.utf16.count)
    #expect(find.findPosition == (3, 4))
    // низ переписали, того, что выше, это не трогает
    let start = (view.string as NSString).range(of: "Send three").location
    view.textStorage?.replaceCharacters(in: NSRange(location: start, length: 10), with: "готово")
    find.textChanged(end: start + 10, delta: -4)
    #expect(find.findPosition == (3, 3))
    // все стерли (/clear), потом слово появилось снова
    view.string = ""
    find.textChanged(end: 100, delta: -100)
    #expect(find.findPosition == (0, 0))
    view.string = "send"
    find.textChanged(end: 0, delta: 4)
    #expect(find.findPosition == (1, 1))
}

@MainActor
@Test func remoteFindSurvivesOddPatterns() {
    var regex = SearchOptions()
    regex.regex = true
    #expect(RemoteMacFind.matches("a(b", "a(", regex).isEmpty)
    #expect(RemoteMacFind.matches("a(b", "a(", .init()).count == 1)
    #expect(RemoteMacFind.matches("bbb", "a*", regex).isEmpty && RemoteMacFind.matches("текст", "", .init()).isEmpty)
    #expect(RemoteMacFind.matches("один\nдва", "^два$", regex) == [NSRange(location: 5, length: 3)])
    #expect(RemoteMacFind.matches(String(repeating: "a ", count: 5000), "a", .init()).count == RemoteMacFind.limit)
    var word = SearchOptions()
    word.wholeWord = true
    #expect(RemoteMacFind.matches("запрос, запросы", "запрос", word).count == 1)
}

@MainActor
@Test func remoteFindLoadsTheWholeHistory() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("экран") { m.feed?.lines.isEmpty == false }
    let feed = try #require(m.feed), first = try #require(feed.lines.first).row
    #expect(m.canFind && feed.canLoadEarlier)
    let board = NSPasteboard(name: .find), before = board.string(forType: .string)
    feed.find.findTerm = "строка"
    feed.find.find(.showFindInterface)
    try await until("история") { (feed.lines.first?.row ?? first) < first - RemoteMacFeed.step }
    feed.find.closeFind()
    board.clearContents()
    if let before { board.setString(before, forType: .string) }
    m.screenLocked()
    #expect(!m.canFind)
}

@MainActor
@Test func remotePaletteShowsCommandsOnlyWhenAsked() {
    func item(_ id: String, _ group: PaletteItem.Group, _ title: String) -> PaletteItem { .init(id: id, group: group, title: title, detail: "", run: {}) }
    let all = [item("t", .sessions, "Вебхуки"), item("c", .thisSession, "/compact"), item("p", .projects, "ledger"), item("n", .tools, "Новая сессия")]
    #expect(RemoteMacPalette.filter(all, " ").map(\.id) == ["t", "n"])
    #expect(RemoteMacPalette.filter(all, "compact").map(\.id) == ["c"] && RemoteMacPalette.filter(all, "ledger").map(\.id) == ["p"])
}

// MARK: заметки

@MainActor
@Test func remoteMacNoteReadOnTheOtherMacIsNotNewHere() async throws {
    let net = Net(), keys = FakeKeys()
    let suite = "remote-mac-test-" + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let mac = try await paired(net, keys)
    let m = RemoteMacMode(store: RemoteMacStore(dir: NSTemporaryDirectory() + suite), keys: keys, dial: { net.dial($0) }, now: { net.t }, defaults: defaults)
    m.enter(mac)
    try await until("заметка новая") { m.connected && m.session?.notes.first.map(m.isNew) == true }
    net.tabs.notesRead = ["n1"]
    net.host.refreshTabs()
    try await until("прочитана на том Mac") { m.session?.notes.first.map(m.isNew) == false }
    #expect(m.notesSeen == Int(mac.pairedAt))
    m.leave()
}

@MainActor
@Test func remoteMacShowsNotesAndPutsThemIntoTheRightTab() async throws {
    let net = Net(), keys = FakeKeys()
    let suite = "remote-mac-test-" + UUID().uuidString, defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    func window() -> RemoteMacMode {
        RemoteMacMode(store: RemoteMacStore(dir: NSTemporaryDirectory() + suite), keys: keys, dial: { net.dial($0) }, now: { net.t }, defaults: defaults)
    }
    let mac = try await paired(net, keys), m = window()
    m.enter(mac)
    try await until("заметки") { m.connected && m.session?.notes.isEmpty == false }
    let s = try #require(m.session)
    #expect(s.notes == net.tabs.remoteNotes())
    // заметка старше сопряжения новой не считается
    #expect(m.notesSeen == Int(mac.pairedAt) && s.notes[0].at > m.notesSeen)
    #expect(m.tab(for: s.notes[0])?.id == "a")
    var other = s.notes[0]
    other.tab = "t"
    #expect(m.tab(for: other) == nil)
    let note = s.notes[0].entry
    await m.insertNote(note, into: "a")
    #expect(m.drafts["a"]?.contains("> Heads up · Фикс по догадке") == true && net.tabs.typed.isEmpty)
    // второй клик по той же заметке ничего не добавляет
    await m.insertNote(note, into: "a")
    #expect(m.drafts["a"] == note.offerText)
    // потом ее вставила и кнопка на карточке: здешняя копия уходит
    m.draftChanged("другой текст", in: "a")
    #expect(m.drafts["a"] == note.offerText)
    let there = "Here is a note:\n> Heads up · " + note.headline.replacingOccurrences(of: " ", with: "\n", options: [], range: note.headline.range(of: " "))
    m.draftChanged(there, in: "a")
    #expect(m.drafts["a"] == nil)
    // дописанную руками не трогаем
    await m.insertNote(note, into: "a")
    m.drafts["a"]! += "сделай так"
    m.draftChanged(there, in: "a")
    #expect(m.drafts["a"]?.hasSuffix("сделай так") == true)
    m.drafts["a"] = nil
    // уже стоит в поле на том Mac: переходим во вкладку и ждем ее экран, но не вписываем
    net.tabs.draft = there
    m.select("t")
    await m.insertNote(note, into: "a")
    #expect(m.selected == "a" && m.drafts["a"] == nil && m.feed?.screen?.draft == there)
    net.tabs.draft = nil

    // прочитанное помнится и после перезапуска, а после блокировки заметок не видно
    #expect(m.isNew(s.notes[0]) && net.tabs.notesRead.isEmpty)
    m.notesShown()
    #expect(m.notesSeen == s.notes[0].at)
    // тот Mac узнает, что заметку прочли, и сам присылает ее прочитанной
    try await until("прочитано на том Mac") { net.tabs.notesRead == ["n1"] && s.notes[0].read }
    m.screenLocked()
    #expect(s.shownNotes.isEmpty && !s.notes.isEmpty)
    m.leave()
    let again = window()
    again.enter(mac)
    #expect(again.notesSeen == 1_797_145_727)
    again.leave()
    try again.forget(mac)
    #expect(defaults.dictionaryRepresentation().keys.allSatisfy { !$0.hasPrefix("remoteMac.notesSeen.") })
}

// MARK: файлы, перевод, очередь

@MainActor
private func uploadsDir(_ net: Net) -> String {
    let dir = NSTemporaryDirectory() + "remote-mac-uploads-" + UUID().uuidString
    net.host.uploads.dir = dir
    return dir
}

@MainActor
@Test func remoteMacUploadsAFileInPartsAndSurvivesADrop() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys), dir = uploadsDir(net)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    // срез с ненулевым началом: индексы частей не должны считаться от нуля
    let data = Data((0..<(RemoteUploads.partSize * 3 + 7)).map { UInt8($0 % 251) }).dropFirst(3)
    var seen: [Double] = []
    let path = try await s.upload(.tab("a"), name: "снимок экрана.png", data: data) { part in
        seen.append(part)
        // ответ на вторую часть пришел, и связь пропала. Остальные ответы к этому времени могли уже дойти: части уходят
        // вперед, поэтому файл с потерянными ответами проверяет remoteMacSendsPartsAhead
        if seen.count == 2 { net.drop() }
    }
    #expect(path.hasPrefix(dir) && path.hasSuffix("снимок_экрана.png"))
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == data)
    #expect(seen.count == 4 && seen.last == 1)
    try await until("новая связь") { net.dials == 3 && s.connection == .online }
    await #expect(throws: RemoteMacError.refused("read-only")) { try await s.upload(.tab("t"), name: "a.txt", data: Data([1])) }
    s.stop()
}

/// Части уходят вперед, не больше восьми без ответа. Связь пропала посередине, и файл продолжается с неподтвержденной.
@MainActor
@Test func remoteMacSendsPartsAhead() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys), dir = uploadsDir(net)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    s.start()
    try await until("связь") { s.connection == .online }
    let data = Data((0..<(RemoteUploads.partSize * 20 + 7)).map { UInt8(truncatingIfNeeded: $0 / 251) })
    try await Task.sleep(for: .milliseconds(100))  // сеанс задал свои первые вопросы, дальше в сети только файл
    net.held = []
    var steps: [Double] = []
    let sending = Task { @MainActor in try await s.upload(.tab("a"), name: "видео.mov", data: data) { steps.append($0) } }
    try await until("части ушли") { net.held?.count == RemoteMacSession.partsAhead }
    try await Task.sleep(for: .milliseconds(30))
    #expect(net.held?.count == RemoteMacSession.partsAhead && steps.isEmpty)
    // три ответа дошли, остальные пропали вместе со связью
    let late = net.held?.prefix(3) ?? []
    net.held = []
    late.forEach { $0() }
    try await until("подтверждены три") { steps.count == 3 }
    net.held = nil
    net.drop()
    let path = try await sending.value
    #expect(FileManager.default.contents(atPath: path) == data)
    #expect(steps.count == 21 && steps == steps.sorted() && steps.last == 1)
}

@MainActor
@Test func remoteAttachmentsGoOneByOneAndTellWhatFailed() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys), dir = uploadsDir(net)
    let here = URL(fileURLWithPath: NSTemporaryDirectory() + "remote-mac-files-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
    defer { [dir, here.path].forEach { try? FileManager.default.removeItem(atPath: $0) } }
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    let log = here.appendingPathComponent("a.log"), empty = here.appendingPathComponent("empty.txt")
    try Data("лог".utf8).write(to: log)
    try Data().write(to: empty)
    let files = m.attachments("a", try #require(m.session))
    files.add([log, empty, here, log, here.appendingPathComponent("нет.txt")])
    #expect(files.items.count == 4 && !files.allReady)
    try await until("файлы") { files.items.allSatisfy { if case .ready = $0.state { true } else if case .failed = $0.state { true } else { false } } }
    #expect(files.paths.count == 1 && files.items.dropFirst().map(\.state) == [.failed("empty-file"), .failed("folder"), .failed("unreadable")])
    #expect(try String(contentsOfFile: files.paths[0], encoding: .utf8) == "лог")

    // не ушедший файл не дает отправить запрос без него, а после исправления уходит
    try Data("уже не пустой".utf8).write(to: empty)
    files.retry(files.items[1].id)
    files.remove(Set(files.items.suffix(2).map(\.id)))
    try await until("повтор") { files.allReady }
    #expect(files.items.count == 2 && files.paths.count == 2)

    // вкладку сменили и вернулись: файлы те же; ушли с того Mac: их больше нет
    #expect(m.attachments("a", try #require(m.session)) === files)
    m.leave()
    #expect(files.items.isEmpty)
    #expect(RemoteAttachments.compose(" смотри \n", paths: ["/a", "/b"]) == "смотри\n\n/a\n/b")
    #expect(RemoteAttachments.compose("", paths: ["/a"]) == "/a" && RemoteAttachments.compose(" как есть ", paths: []) == " как есть ")
}

/// Ушли к себе и вернулись: недописанный запрос, файлы и номер просьбы без ответа на месте. Забыли Mac или сопрягли
/// заново: ничего от него не осталось.
@MainActor
@Test func remoteMacKeepsUnsentPromptsWhenYouLeave() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys), dir = uploadsDir(net)
    let here = URL(fileURLWithPath: NSTemporaryDirectory() + "remote-mac-files-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
    defer { [dir, here.path].forEach { try? FileManager.default.removeItem(atPath: $0) } }
    let mac = try await paired(net, keys)
    try m.save(mac)
    m.enter(mac)
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    let ready = here.appendingPathComponent("a.log"), late = here.appendingPathComponent("b.log")
    try Data("лог".utf8).write(to: ready)
    try Data("второй".utf8).write(to: late)
    let files = m.attachments("a", try #require(m.session))
    files.add([ready])
    try await until("файл") { files.allReady }
    let path = files.paths[0]
    m.drafts = ["a": "почини вебхуки"]
    // второй файл в пути, а запрос другой вкладки остался без ответа
    net.mute = true
    files.add([late])
    m.session?.unanswered["send x"] = .init(req: "r1", at: net.t)
    m.leave()
    #expect(m.drafts.isEmpty && files.items.isEmpty)
    net.mute = false

    m.enter(mac)
    #expect(m.drafts == ["a": "почини вебхуки"] && m.session?.unanswered["send x"]?.req == "r1")
    try await until("вкладки снова") { m.connected && m.selected == "a" }
    let again = m.attachments("a", try #require(m.session))
    #expect(again !== files && again.items.map(\.name) == ["a.log", "b.log"] && again.paths.first == path)
    try await until("второй файл") { again.allReady }

    // от другого Mac здесь ничего не видно
    func nothing() throws -> Bool { try m.drafts.isEmpty && m.attachments("a", try #require(m.session)).items.isEmpty }
    var other = mac
    other.mailbox = "другой"
    other.phoneId = "другой"
    m.enter(other)
    #expect(try nothing())
    m.leave()
    try m.forget(mac)
    m.enter(mac)
    #expect(try nothing())
}

@Test func remoteAttachmentsTakeFilesAndImagesButLeaveText() throws {
    let board = NSPasteboard(name: .init("agentmeister-test-" + UUID().uuidString))
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("просто текст", forType: .string)
    #expect(RemoteAttachments.files(in: board) == nil)
    let url = URL(fileURLWithPath: "/tmp/report.pdf")
    board.clearContents()
    board.writeObjects([url as NSURL])
    #expect(RemoteAttachments.files(in: board)?.map(\.path) == ["/tmp/report.pdf"])
}

@MainActor
@Test func remoteMacSwitchesModesAndUpdates() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("режимы") { m.connected && m.session?.status != nil }
    let s = try #require(m.session)
    #expect(s.status == net.tabs.status && s.shownStatus?.modes == ["humanize": false, "guard": true])
    m.setMode("humanize", on: true)
    #expect(m.switching == ["humanize"])
    // новое состояние присылает тот Mac
    try await until("включен") { s.status?.modes["humanize"] == true && m.switching.isEmpty }
    #expect(net.tabs.status.modes["humanize"] == true && m.failure == nil)
    // не вышло: строка возвращается, окно говорит об этом
    m.setMode("guard", on: false)
    try await until("отказ") { m.failure == "failed" && m.switching.isEmpty }
    #expect(s.status?.modes["guard"] == true)
    await #expect(throws: RemoteMacError.refused("bad-request")) { try await s.setMode("rm", on: true) }

    try await s.update(install: false)
    try await until("проверка") { s.status?.update?.state == .checking }
    // ставить пока нечего
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.update(install: true) }
    net.tabs.status.update = .init(version: "1.75.0", state: .found, found: "1.76.0", ready: "1.76.0")
    net.host.refreshTabs()
    try await until("скачана") { s.status?.update?.ready == "1.76.0" }
    try await s.update(install: true)
    try await until("ставится") { net.tabs.installs == 1 }
    m.screenLocked()
    #expect(s.shownStatus == nil)
}

@Test func remoteStatusTakesOnlyWhatItKnows() {
    let full = RemoteStatus(modes: ["humanize": true, "lid": false], update: .init(version: "1.75.0", state: .found, found: "1.76.0", ready: nil, auto: false))
    #expect(RemoteStatus(wire: full.json) == full)
    let odd = RemoteStatus(wire: ["modes": ["humanize": true, "rm -rf": true, "guard": "yes"], "update": ["version": "1.0\nevil"]])
    #expect(odd.modes == ["humanize": true] && odd.update == nil)
    let l = L("en")
    func text(_ u: RemoteStatus.Update) -> (String, Bool) { RemoteUpdateRow.text(u, l) }
    #expect(text(.init(version: "1", state: .current)) == ("1 is the latest version", true))
    #expect(text(.init(version: "1", state: .found, found: "2")).1 == false)
    #expect(text(.init(version: "1", state: .found, found: "2", auto: false)).1 == true)
    #expect(text(.init(version: "1", state: .checking, ready: "2")).0 == "Restart to update to 2")
}

/// Проверка на том Mac кончилась, а версия не скачана: «Скачивается» висеть не должно.
@Test func remoteUpdateStopsDownloadingWhenTheCheckEnds() {
    #expect(Updates.settled(.found, ready: false, auto: true, failed: true) == .failed)
    #expect(Updates.settled(.found, ready: false, auto: true, failed: false) == .idle)
    #expect(Updates.settled(.found, ready: true, auto: true, failed: false) == .found)
    #expect(Updates.settled(.found, ready: false, auto: false, failed: false) == .found)
    #expect(Updates.settled(.checking, ready: false, auto: true, failed: false) == .failed)
    #expect(Updates.settled(.current, ready: false, auto: true, failed: true) == .current)
}

@MainActor
@Test func remoteMacTranslatesAndTakesTheQueueBack() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("вкладки") { m.connected && m.selected == "a" }
    let s = try #require(m.session)
    #expect(try await s.translate("проверь тесты").text == "check the tests")
    let slash = try await s.translate("/compact")
    #expect(slash.text == nil && slash.reason == "слэш-команда")
    #expect(!m.disabled(.translateInput) && m.run(.translateInput) && m.translateRequests == 1)
    m.select("t")
    #expect(m.disabled(.translateInput) && m.run(.translateInput) && m.translateRequests == 1)
    net.tabs.translateKey = false
    await #expect(throws: RemoteMacError.refused("no-key")) { _ = try await s.translate("проверь") }

    #expect(m.session?.hello.canModels == true)
    #expect(try await s.models("a").items.first(where: \.on)?.id == "opus")
    try await s.setModel("a", "sonnet")
    #expect(try await s.models("a").items.first(where: \.on)?.id == "sonnet")
    await #expect(throws: RemoteMacError.refused("no-model")) { try await s.setModel("a", "gpt") }
    #expect(try await s.models("a").efforts.last == "max")
    try await s.setEffort("a", "low")
    #expect(net.tabs.effort == "low")
    await #expect(throws: RemoteMacError.refused("no-effort")) { try await s.setEffort("a", "ultra") }
    await #expect(throws: RemoteMacError.refused("no-tab")) { _ = try await s.models("zz") }
    #expect(RemoteScreen(wire: ["lines": ["a"], "model": ["name": "Opus 5.6", "effort": "high"]]).model == RemoteModel(name: "Opus 5.6", effort: "high"))

    // текст из очереди встает в черновик своей вкладки, даже если открыта уже другая
    m.drafts["a"] = "и еще"
    m.insert(try await s.queueEdit("a"), into: "a", first: true)
    #expect(m.drafts["a"] == "fix the flaky test\nи еще" && m.draftPushes == 1)
    await #expect(throws: RemoteMacError.refused("gone")) { _ = try await s.queueEdit("a") }
    m.insert("/review ", into: "t", first: true, separator: "")
    #expect(m.drafts["t"] == "/review ")
    m.insert("конец", into: "a")
    #expect(m.drafts["a"] == "fix the flaky test\nи еще\nконец")
    // запрос ушел, а поле вкладки уже закрыто: черновика быть не должно. Дописанное за это время остается
    m.drafts["a"] = "почини и проверь"
    let pushes = m.draftPushes
    m.replaceDraft("почини", with: nil, in: "a")
    #expect(m.drafts["a"] != nil && m.draftPushes == pushes)
    m.replaceDraft("почини и проверь", with: nil, in: "a")
    #expect(m.drafts["a"] == nil && m.draftPushes == pushes + 1)
}

@Test func remoteQueueReadsMessagesAboveTheirMarks() {
    let screen = ["⏺ Делаю", "", "❯ первое сообщение, которое", "  перенеслось", "  ⎿  Queued · ctrl+x ctrl+s to send now", "",
                  "❯ второе", "  ⎿  ctrl+x ctrl+s to send now", "", "❯ Press up to edit queued messages"]
    #expect(RemoteQueue.queued(screen))
    #expect(RemoteQueue.messages(screen) == ["первое сообщение, которое перенеслось", "второе"])
    // верх сообщения ушел за край экрана: без текста, но очередь видна
    #expect(RemoteQueue.messages(["  хвост", "  ⎿  Queued · ctrl+x ctrl+s to send now"]).isEmpty)
    #expect(!RemoteQueue.queued(["❯ обычный запрос", "", "⏺ ответ"]))
}

@MainActor
@Test func remoteTabsKeepChildrenNextToTheirParent() {
    func tab(_ id: String, _ parent: String? = nil) -> RemoteTab {
        RemoteTab(id: id, title: "", project: "", agent: "claude", status: "idle", direct: false, subscription: nil, exit: nil,
                  strict: false, readOnly: false, parent: parent)
    }
    #expect(RemoteMacMode.ordered([tab("a"), tab("b"), tab("c", "a"), tab("d", "нет")]).map(\.id) == ["a", "c", "b", "d"])
    // родители по кругу не теряются и не зацикливают
    #expect(RemoteMacMode.ordered([tab("a", "b"), tab("b", "a")]).map(\.id).sorted() == ["a", "b"])
    let before = [tab("a"), tab("b"), tab("c")]
    #expect(RemoteMacMode.next(selected: "b", before: before, now: [tab("a"), tab("c")]) == "c")
    #expect(RemoteMacMode.next(selected: "c", before: before, now: [tab("a"), tab("b")]) == "b")
    #expect(RemoteMacMode.next(selected: "a", before: before, now: []) == nil)
}

@MainActor
@Test func remoteModeLeavesNoLocalTabInFront() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { tab.terminate() }
    workspace.tabs = [tab]
    workspace.selected = tab.id
    #expect(workspace.visibleTab(remote: false) === tab)
    #expect(workspace.visibleTab(remote: true) == nil)
}

private func screen(_ rows: Range<Int>, oldest: Int = 0) -> RemoteScreen {
    var s = RemoteScreen(lines: rows.map { "строка \($0)" })
    s.rows = Array(rows)
    s.oldest = oldest
    return s
}

@Test func remoteScrollbackHasNoHolesAndNoDoubles() {
    var b = RemoteMacScrollback()
    b.show(screen(100..<140))
    #expect(b.first == 100 && b.gap(before: screen(100..<140)) == nil)
    // экран ушел ниже, чем он высотой: пропущенное догружается
    let next = screen(190..<230)
    #expect(b.gap(before: next) == 100..<190)
    b.append(screen(100..<190))
    b.show(next)
    #expect(b.lines.map(\.row) == Array(100..<230))
    let joined = b.prepend(screen(60..<100), before: 100)
    #expect(joined)
    #expect(b.lines.map(\.row) == Array(60..<230))
    // кусок пришел поздно, когда история уже началась с другой строки
    let late = b.prepend(screen(60..<100), before: 100)
    #expect(!late)
    // от пропущенного пришел только низ: старое выше дыры не склеивается
    var cut = RemoteMacScrollback()
    cut.show(screen(0..<40))
    cut.append(screen(60..<90))
    cut.show(screen(90..<130))
    #expect(cut.lines.map(\.row) == Array(60..<130))
    // /clear: экран вернулся выше, строки под ним больше не те
    b.show(screen(80..<90))
    #expect(b.lines.map(\.row) == Array(60..<90))
    b.show(RemoteScreen(lines: []))
    #expect(b.lines.isEmpty && b.first == nil)
}

@Test func remoteScreenReplacesOnlyWhatChanged() {
    let old = RemoteMacScrollback.lines(screen(0..<10))
    var new = old
    new[9].text = "готово"
    #expect(RemoteScreenEdit(from: old, to: new) == RemoteScreenEdit(head: 9, tail: 0))
    #expect(RemoteScreenEdit(from: Array(old[5...]), to: old) == RemoteScreenEdit(head: 0, tail: 5))
    #expect(RemoteScreenEdit(from: old, to: old) == RemoteScreenEdit(head: 10, tail: 0))
    #expect(RemoteScreenEdit(from: [], to: old) == RemoteScreenEdit(head: 0, tail: 0))
}

@MainActor
@Test func remotePaintReadsPaletteColorsAndSurvivesOddRuns() {
    let theme = TerminalThemes.resolve("dark", windowDark: true), font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    let paint = RemoteMacPaint(theme: theme, font: font, bold: font, columns: 20)
    #expect(paint.color("a1") != nil && paint.color("#ff0000") == NSColor(hex: 0xFF0000))
    #expect(paint.color("a196") == NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
    #expect(paint.color("a256") == nil && paint.color("a-1") == nil && paint.color("красный") == nil)
    let rule = RemoteLine(row: 0, text: String(repeating: "─", count: 200), runs: [.init(start: 0, length: 200, color: "a2", flags: 1)], fill: nil)
    #expect(paint.attributed(rule).string.count == 21)
    let text = RemoteLine(row: 0, text: String(repeating: "слово ", count: 20), runs: [.init(start: 500, length: 5, color: nil, flags: 0)], fill: "#101010")
    #expect(paint.attributed(text).string.count == 121)
    // тема того Mac темная, окно светлое: текст остается читаемым и на фоне окна, и на темной подложке diff
    let light = RemoteMacPaint(theme: TerminalThemes.resolve("light", windowDark: false), font: font, bold: font, columns: 80)
    for (fill, back) in [(nil, NSColor.white), ("#234a30", NSColor(hex: 0x234A30))] as [(String?, NSColor)] {
        let line = light.attributed(RemoteLine(row: 0, text: "abcd", runs: [.init(start: 0, length: 2, color: "a15", flags: 0)], fill: fill))
        for i in [0, 3] {
            let fg = line.attribute(.foregroundColor, at: i, effectiveRange: nil) as? NSColor
            #expect(RemoteMacPaint.contrast(fg ?? back, back) > 4)
        }
    }
}

@Test func remoteQuestionNeedsAnAnswerToEveryPart() {
    let text = #"[{"question":"Где?","options":[{"label":"Тут"},{"label":"Там"}],"multiSelect":true},{"question":"Когда?","options":[]}]"#
    let q = RemoteQuestion.parse(text)
    #expect(q.count == 2 && q[0].options.map(\.label) == ["Тут", "Там"] && RemoteQuestion.parse("{").isEmpty)
    #expect(RemoteQuestion.answers(q, picked: [0: ["Там"]], own: [:]) == nil)
    #expect(RemoteQuestion.answers(q, picked: [0: ["Там", "Тут"]], own: [1: " завтра "]) == ["Где?": "Тут, Там", "Когда?": "завтра"])
}

@Test func remotePromptHistoryReturnsToTheDraft() {
    var h = RemotePromptHistory(items: ["новый", "старый"])
    let steps: [(older: Bool, now: String, next: String?)] = [
        (false, "черновик", nil), (true, "черновик", "новый"), (true, "новый", "старый"), (true, "старый", nil),
        (false, "старый", "новый"), (false, "новый", "черновик"),
    ]
    for step in steps {
        let next = h.move(older: step.older, current: step.now)
        #expect(next == step.next)
    }
}

@MainActor
@Test func remoteSessionNeverStartsOnADirectRoute() {
    let routes = RemoteRoutes(subs: [.init(name: "work", exit: "SE")], cascadeExit: "KZ",
                              defaults: ["claude": .init(mode: "proxy", via: "work"), "codex": .init(mode: "direct"), "agy": .init(mode: "ask"),
                                         "ori": .init(mode: "proxy", via: "удалена")])
    #expect(RemoteNewSessionSheet.initialRoute(routes, agent: "claude") == "work")
    #expect(RemoteNewSessionSheet.initialRoute(routes, agent: "codex") == "")
    #expect(RemoteNewSessionSheet.initialRoute(routes, agent: "agy") == nil)
    #expect(RemoteNewSessionSheet.initialRoute(routes, agent: "ori") == "")
}

/// Клавиши поля запроса: Esc и ⌃C всегда агенту, стрелки, Enter и Tab только из пустого поля и когда у агента меню.
@Test func remoteTypingKnowsWhichKeysAreForTheAgent() {
    let idle = RemoteScreen(lines: ["⏺ Готово", "  esc to interrupt · Enter to steer · Tab to queue", ""])
    let menus = [
        ["Select model", "❯ 1. Opus", "  2. Sonnet", "", "Enter to confirm · Esc to exit", "", ""],
        ["Resume session", "  Press enter to confirm or esc to go back"],
    ].map { RemoteScreen(lines: $0) }
    var waiting = idle
    waiting.draft = "заметка"
    var dialog = idle
    dialog.choice = RemoteChoice(kind: "dialog", title: nil, question: "Do you want to proceed?", options: [])
    for key in ["esc", "ctrl-c", "ctrl-o"] {
        #expect(RemoteTyping.forAgent(key, empty: false, screen: nil) && RemoteTyping.forAgent(key, empty: true, screen: idle))
    }
    for key in ["up", "down", "enter", "tab"] {
        #expect(!RemoteTyping.forAgent(key, empty: true, screen: idle) && !RemoteTyping.forAgent(key, empty: true, screen: nil))
        for screen in menus + [dialog] {
            #expect(RemoteTyping.forAgent(key, empty: true, screen: screen) && !RemoteTyping.forAgent(key, empty: false, screen: screen))
        }
        #expect(RemoteTyping.forAgent(key, empty: true, screen: waiting) == (key == "enter"))
    }
    // ⌃E нужен самому полю, агенту он уходит только из открытой переписки
    let transcript = RemoteScreen(lines: ["⏺ Готово", "", "  Showing detailed transcript · ctrl+o to toggle · ctrl+e to show all", ""])
    #expect(RemoteTyping.forAgent("ctrl-e", empty: true, screen: transcript) && !RemoteTyping.forAgent("ctrl-e", empty: false, screen: transcript))
    #expect(!RemoteTyping.forAgent("ctrl-e", empty: true, screen: idle) && !RemoteInput.transcript(idle.lines))
    #expect(!RemoteInput.transcript(["Showing detailed transcript"] + (1...8).map { "строка \($0)" }))
    // те же слова выше по экрану остались от ответа агента
    #expect(!RemoteTyping.menu(RemoteScreen(lines: ["Press Enter to confirm"] + (1...8).map { "строка \($0)" })))
}

/// Список команд под набранное "/…": порядок, клавиши и закрытие.
@Test func remoteSlashListsCommandsWhileTyping() {
    var s = RemoteSlash(commands: ["compact", "review", "pr-review", "Release"].map { .init(name: $0, description: "", source: "builtin") })
    #expect(s.matches("/").count == 4)
    #expect(s.matches("/re").map(\.name) == ["review", "Release", "pr-review"])
    #expect(s.matches("").isEmpty && s.matches("re").isEmpty && s.matches("/review ").isEmpty && s.matches("/нет").isEmpty)
    // у закрытого и пустого списка клавиши свои
    #expect(s.press("enter", text: "привет") == .none && s.press("ctrl-c", text: "/re") == .none)
    #expect(s.press("up", text: "/re") == .handled && s.cursor == 0)
    for _ in 0..<5 { #expect(s.press("down", text: "/re") == .handled) }
    #expect(s.cursor == 2 && s.press("enter", text: "/re") == .pick("pr-review") && s.press("tab", text: "/re") == .pick("pr-review"))
    s.typed("/review")
    // набрана целиком: Enter отправляет, Tab дописывает пробел
    #expect(s.press("enter", text: "/review") == .none && s.press("tab", text: "/review") == .pick("review"))
    #expect(s.press("esc", text: "/review") == .handled && s.matches("/review").isEmpty)
    s.typed("/revie")
    #expect(s.matches("/revie").isEmpty)
    s.typed("/")
    #expect(s.matches("/").count == 4)
}

/// Показатели над терминалом: доли, уровни и время сброса.
@Test func remoteGaugesReadTheMeter() {
    let l = L("en"), now = Date(timeIntervalSince1970: 1_765_800_000)
    var meter = RemoteMeter(context: .init(used: 305_000, size: 1_000_000),
                            limits: [.init(kind: "five_hour", used: 4, resets: 0), .init(kind: "seven_day", used: 79, resets: 1_765_800_060), .init(kind: "seven_day_fable", used: 90, resets: 0)])
    let all = RemoteGauge.all(meter, l, now: now)
    #expect(all.map(\.value).suffix(3) == ["4%", "79%", "90%"] && all[0].share == 0.305)
    // контекст больше 200 тыс. пора сжать, хотя окно занято на треть
    #expect(all.map(\.level) == [.warn, .ok, .warn, .danger])
    #expect(all[0].detail == "305k of 1M" && all[1].detail == "reset time unknown" && all[2].detail.hasPrefix("resets "))
    meter = RemoteMeter(context: .init(used: 40_000, size: nil), limits: [.init(kind: "five_hour", used: 0, resets: 0)])
    let few = RemoteGauge.all(meter, l, now: now)
    #expect(few[0].share == nil && few[0].value == "40k" && few[0].level == .ok && few[1].detail == "new window")
    #expect(RemoteGauge.all(RemoteMeter(), l).isEmpty)
}

/// Кадры анимации Claude Code и знаки вроде ⚠ рисуются текстом, а эмодзи остаются цветными.
@MainActor
@Test func remoteScreenDrawsSymbolsAsText() {
    let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    func drawn(_ s: String) -> [String] { RemoteMacPaint.symbols(s, font: font).map { (s as NSString).substring(with: $0.0) } }
    #expect(drawn("🧪 ✳ Lollygagging… ✻ ✢ ⚠ ⏸ готово") == ["✳", "✻", "✢", "⚠", "⏸"])
    #expect(drawn("✅ 🧪 ⚠\u{FE0F} ─ обычный текст 12%").isEmpty)
    // что выбрала бы сама система для каждого знака после разметки
    let paint = RemoteMacPaint(theme: TerminalThemes.resolve(TerminalPrefs.colors, windowDark: true), font: font, bold: font, columns: 0)
    let line = paint.attributed(RemoteLine(row: 0, text: "✳ Думаю", runs: [.init(start: 0, length: 7, color: "#d97757", flags: 1)], fill: nil))
    let storage = NSTextStorage(attributedString: line)
    storage.fixAttributes(in: NSRange(location: 0, length: storage.length))
    #expect((storage.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)?.fontName == "Menlo-Regular")
}

/// Нажатия уходят по порядку, даже когда их больше, чем успевает подтвердить тот Mac.
@MainActor
@Test func remoteFeedSendsEveryKeyInOrder() async throws {
    let net = Net(), keys = FakeKeys(), m = mode(net, keys)
    m.enter(try await paired(net, keys))
    defer { m.leave() }
    try await until("экран") { m.feed?.lines.isEmpty == false }
    let feed = try #require(m.feed)
    let pressed = ["down", "down", "up", "tab", "enter", "esc", "ctrl-c"]
    pressed.forEach(feed.press)
    try await until("все клавиши") { net.tabs.typed.count >= pressed.count }
    #expect(net.tabs.typed.map(\.1) == pressed.map { RemoteInput.keys[$0]! } && feed.actionError == nil)
}

/// Поле получает настоящие нажатия: Esc, ⌃C в русской раскладке, и набор после клика по тексту экрана.
@MainActor
@Test func remotePromptFieldHandsKeysToTheAgent() throws {
    var pressed: [String] = [], sent = 0, menu = true
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: RemotePromptField(
        text: .constant(""), height: .constant(22), onSend: { _ in sent += 1 }, onHistory: { _ in false }, onTab: { false },
        onKey: { key in
            guard menu || key == "esc" || key == "ctrl-c" else { return false }
            pressed.append(key)
            return true
        }, onFiles: { _ in }))
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let field = try #require(RemotePromptField.Field.current)
    #expect(field.window === window && window.makeFirstResponder(field))
    func press(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = [], to view: NSView) throws {
        view.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)))
    }
    try press(53, "\u{1b}", to: field)
    try press(8, "с", .control, to: field)
    try press(126, "\u{F700}", [.function, .numericPad], to: field)
    try press(125, "\u{F701}", [.function, .numericPad], to: field)
    try press(48, "\t", to: field)
    try press(36, "\r", to: field)
    #expect(pressed == ["esc", "ctrl-c", "up", "down", "tab", "enter"] && sent == 0)
    menu = false
    try press(36, "\r", to: field)
    #expect(sent == 1 && pressed.count == 6)

    let screen = RemoteTextView(frame: NSRect(x: 0, y: 50, width: 400, height: 100))
    host.addSubview(screen)
    #expect(window.makeFirstResponder(screen))
    try press(53, "\u{1b}", to: screen)
    #expect(pressed.last == "esc" && pressed.count == 7 && window.firstResponder === field)
}

@MainActor
@Test func attachedImagesHaveThumbnails() throws {
    let file = URL(fileURLWithPath: NSTemporaryDirectory() + "thumb-" + UUID().uuidString + ".png")
    defer { try? FileManager.default.removeItem(at: file) }
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 800, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    try #require(rep.representation(using: .png, properties: [:])).write(to: file)
    let small = try #require(ImageFiles.thumbnail(file, side: 156))
    #expect(small.width == 156 && small.height == 104)
    #expect(ImageFiles.thumbnail(URL(fileURLWithPath: "/dev/null"), side: 156) == nil)
    #expect(RemoteAttachments.Item(url: file).isImage && RemoteAttachments.Item(url: URL(fileURLWithPath: "/x/a.HEIC")).isImage)
    #expect(!RemoteAttachments.Item(url: URL(fileURLWithPath: "/x/webhooks.log")).isImage && !RemoteAttachments.Item(url: URL(fileURLWithPath: "/x/Makefile")).isImage)
}

/// Полоса над чужой вкладкой ходит по запросам так же, как ⌘↑ и ⌘↓ у своей.
@MainActor
@Test func remotePromptBarFollowsTheTopOfTheScreen() {
    let marks = [PromptMark(row: 10, text: "a"), PromptMark(row: 40, text: "b"), PromptMark(row: 90, text: "c")]
    func target(_ top: Int, _ covered: Int, _ forward: Bool) -> RemoteMacPrompts.Target {
        RemoteMacPrompts.target(marks, .init(top: top, covered: covered), forward: forward)
    }
    #expect(RemoteMacPrompts.pinned(marks, .init(top: 0, covered: 1)) == nil)
    #expect(RemoteMacPrompts.pinned(marks, .init(top: 39, covered: 40)) == 1)
    // вверх: сперва к началу этого ответа, а с него к прошлому запросу
    #expect(target(60, 61, false) == .prompt(1) && target(40, 41, false) == .prompt(0) && target(10, 11, false) == .none)
    #expect(target(0, 1, true) == .prompt(0) && target(40, 41, true) == .prompt(2) && target(90, 91, true) == .bottom)
    #expect(RemoteMacPrompts.target([], .init(top: 0, covered: 0), forward: true) == .none)

    // строки запроса еще нет: сперва история, потом переход
    let p = RemoteMacPrompts()
    var first = 50, loaded: [Int] = [], revealed: [Int] = []
    p.edge = { .init(top: 60, covered: 61) }
    p.first = { first }
    p.load = { loaded.append($0) }
    p.reveal = { revealed.append($0) }
    p.show(marks)
    #expect(p.pinned == 1)
    p.go(0)
    #expect(loaded == [10] && revealed.isEmpty)
    first = 5
    p.arrive()
    #expect(revealed == [10] && p.goal == nil)
    // уже здесь: сразу, без загрузки
    p.go(2)
    #expect(loaded == [10] && revealed == [10, 90])
}

/// Настоящий текст в окне: где верх, что закрыто полосой, и переход ставит строку первой.
@MainActor
@Test func remoteScreenKnowsTheRowUnderThePromptBar() async throws {
    let find = RemoteMacFind(), prompts = RemoteMacPrompts()
    let lines = (0..<200).map { RemoteLine(row: 1000 + $0, text: "row \($0)", runs: [], fill: nil) }
    prompts.show([PromptMark(row: 1030, text: "a"), PromptMark(row: 1120, text: "b")])
    let host = NSHostingView(rootView: RemoteScreenView(lines: lines, dark: true, style: "x", canLoadEarlier: false, find: find, prompts: prompts) {})
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(100))
    // открыт низ: ответ на последний запрос
    #expect(prompts.pinned == 1)
    prompts.go(0)
    #expect(prompts.edge()?.top == 1030 && prompts.pinned == 0)
    prompts.jump(forward: true)
    #expect(prompts.edge()?.top == 1120 && prompts.pinned == 1)
    prompts.jump(forward: false)
    #expect(prompts.edge()?.top == 1030)
    prompts.jump(forward: false)
    #expect(prompts.edge()?.top == 1030)
    prompts.jump(forward: true)
    prompts.jump(forward: true)
    #expect((prompts.edge()?.top ?? 0) > 1150)
}

// MARK: ссылки и браузер

/// Настоящий терминал: адрес OSC 8 доходит до экрана другого Mac, в том числе со строк, ушедших в историю.
@MainActor
@Test func namedLinksTravelWithTheScreen() async throws {
    let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 200))
    let link = { (url: String, text: String) in "\u{1b}]8;;\(url)\u{1b}\\\(text)\u{1b}]8;;\u{1b}\\" }
    view.feed(text: "см. " + link("https://example.com/a?b=1;c=2", "вкладка «Ролик»") + " тут\r\n" + link("file:///etc/passwd", "файл") + "\r\n")
    for i in 0..<60 { view.feed(text: "строка \(i)\r\n") }
    view.feed(text: link("https://example.com/last", "последняя"))
    try await until("текст") { view.terminalContentSnapshot(region: .viewport).map { RemoteInput.screen($0.rows).lines.contains { $0.contains("последняя") } } == true }
    let top = try #require(view.terminalContentSnapshot(region: .viewport)).liveTopRow
    #expect(top > 10)
    let rows = try #require(view.terminalContentSnapshot(region: .rows(0..<(top + 30)))).rows
    let screen = RemoteInput.screen(rows, links: view.core.links(0..<(top + 30)))
    // пробел внутри ссылки ее не рвет, точка с запятой в адресе тоже
    #expect(screen.runs[0] == [.init(start: 4, length: 15, color: nil, flags: 0, link: "https://example.com/a?b=1;c=2")])
    #expect(screen.lines[1] == "файл" && screen.runs[1].isEmpty)
    let last = try #require(screen.lines.firstIndex(of: "последняя"))
    #expect(screen.runs[last].first?.link == "https://example.com/last")

    let wire = RemoteScreen(wire: ["lines": screen.lines, "runs": screen.runs.map { $0.map(\.json) }])
    #expect(wire.runs == screen.runs)
    #expect(RemoteScreen(wire: ["lines": ["abc"], "runs": [[[0, 3, "", 0, "file:///etc/passwd"]]]]).runs[0].first?.link == nil)
    #expect(RemoteScreen.Run(start: 0, length: 1, color: nil, flags: 0).json.count == 4)
    // адреса занимают место в сообщении: экран режется с их учетом
    let heavy = RemoteScreen(lines: Array(repeating: "x", count: 40), runs: Array(repeating: [.init(start: 0, length: 1, color: nil, flags: 0, link: "https://e.com/" + String(repeating: "a", count: 2000))], count: 40))
    let fitted = heavy.fit(limit: 48_000)
    #expect(try JSONSerialization.data(withJSONObject: fitted.runs.map { $0.map(\.json) }).count < 50_000 && !fitted.lines.isEmpty)
}

@MainActor
@Test func linksAreFoundInTheText() {
    func urls(_ s: String) -> [String] { RemoteLinks.find(s).map { (s as NSString).substring(with: $0) } }
    #expect(urls("(см. https://x.y/a). и http://z.w/b_(c), конец") == ["https://x.y/a", "http://z.w/b_(c)"])
    #expect(urls("нет ссылок: ftp://x") == [])
    // именованная главнее того, что видно в тексте
    let text = "https://x.y/обрыв и https://x.y/b"
    let all = RemoteLinks.all(text, [.init(start: 0, length: 17, color: nil, flags: 0, link: "https://x.y/full")])
    #expect(all.map(\.url.absoluteString) == ["https://x.y/full", "https://x.y/b"])
    #expect(RemoteLinks.web("javascript:alert(1)") == nil && RemoteLinks.web("https://") == nil && RemoteLinks.web("https://a b") == nil)
    let paint = RemoteMacPaint(theme: TerminalThemes.resolve(TerminalPrefs.colors, windowDark: true),
                               font: RemoteMacPaint.font(bold: false), bold: RemoteMacPaint.font(bold: true), columns: 0)
    let drawn = paint.attributed(RemoteLine(row: 0, text: text, runs: [], fill: nil))
    #expect((drawn.attribute(.link, at: 23, effectiveRange: nil) as? URL)?.absoluteString == "https://x.y/b")
}

/// Вместо mihomo того Mac: отвечает тем же, но большими буквами.
@MainActor
private final class EchoWeb: RemoteWebSource {
    final class Stream: RemoteWebStream {
        var onData: (Data) -> Void = { _ in }
        var onClose: () -> Void = {}
        var got = Data()
        var closed = false
        func pause(_ on: Bool) {}
        func send(_ data: Data, sent: @escaping @MainActor () -> Void) {
            sent()
            got.append(data)
            onData(Data(String(decoding: data, as: UTF8.self).uppercased().utf8))
        }
        func close() { closed = true }
    }
    var refuse: RemoteRefusal?
    var vias: [String?] = []
    var streams: [Stream] = []
    func webRoute(via: String?) -> Result<RemoteWebRoute, RemoteRefusal> {
        vias.append(via)
        return refuse.map { .failure($0) } ?? .success(RemoteWebRoute(port: 1, zone: "Asia/Almaty", language: "kk-KZ", exit: "KZ"))
    }
    func connect(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) -> RemoteWebStream {
        let s = Stream()
        s.onData = onData
        s.onClose = onClose
        streams.append(s)
        return s
    }
}

@MainActor
@Test func browserGoesThroughTheOtherMac() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let web = EchoWeb()
    net.host.web = web
    let s = session(net, mac, keys)
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    var here = true
    let tunnel = RemoteMacTunnel(macName: "Mac mini", via: "home") { here ? s : nil }

    web.refuse = .webOff
    await #expect(throws: RemoteMacError.refused("web-off")) { try await tunnel.start() }
    #expect(!tunnel.running)
    web.refuse = nil

    // без сессий proxy на том Mac сначала поднимается: ждем, а не показываем отказ
    web.refuse = .proxyStarting
    Task {
        try? await Task.sleep(for: .milliseconds(700))
        web.refuse = nil
    }
    let port = try await tunnel.start()
    #expect(web.vias.count > 3)
    #expect(tunnel.running && tunnel.route?.zone == "Asia/Almaty" && tunnel.route?.exit == "KZ")
    #expect(try await tunnel.start() == port && web.vias.allSatisfy { $0 == "home" })

    var got = Data(), ended = false
    func dial(_ bytes: Data) -> NWConnection {
        got = Data()
        ended = false
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        func read() {
            c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { data, _, done, error in
                MainActor.assumeIsolated {
                    if let data { got.append(data) }
                    if done || error != nil { ended = true } else { read() }
                }
            }
        }
        c.start(queue: .main)
        read()
        c.send(content: bytes, completion: .contentProcessed { _ in })
        return c
    }
    func connect(_ auth: String) -> Data { Data("CONNECT a.com:443 HTTP/1.1\r\nHost: a.com\r\n\(auth)\r\n".utf8) }

    // чужая программа этого Mac: без пароля поток до того Mac не открывается
    let before = web.streams.count
    for auth in ["", "Proxy-Authorization: Basic " + Data("agentmeister:nope".utf8).base64EncodedString() + "\r\n"] {
        let foreign = dial(connect(auth))
        try await until("отказ") { ended }
        #expect(String(decoding: got, as: UTF8.self).hasPrefix("HTTP/1.1 407 ") && web.streams.count == before)
        foreign.cancel()
    }

    // больше одного куска: порядок и целость. Пароль тот Mac не видит
    let password = Data("\(tunnel.user):\(tunnel.password)".utf8).base64EncodedString()
    let body = Data((0..<9000).map { "a\($0)," }.joined().utf8), sent = connect("") + body
    _ = dial(connect("proxy-authorization: basic \(password)\r\n") + body)
    try await until("эхо") { got.count == sent.count }
    #expect(got == Data(String(decoding: sent, as: UTF8.self).uppercased().utf8))
    // пробные потоки закрыты, открыт один
    let stream = try #require(web.streams.last)
    #expect(web.streams.dropLast().allSatisfy(\.closed) && !stream.closed && stream.got == sent)
    // mihomo закрыл соединение: закрывается и здесь
    stream.onClose()
    try await until("конец") { ended }

    // окно ушло от того Mac
    here = false
    await #expect(throws: RemoteMacError.refused("away")) { try await tunnel.probe() }
    tunnel.stop()
    #expect(!tunnel.running)
}

/// Расшифровка идет не на главном потоке, порядок сообщений при этом держит читатель.
@Test func remoteMacReaderKeepsTheOrderAndDecodesPageBytes() async throws {
    let key = Data.random(32), send = NoiseCipher(key), reader = RemoteMacReader(NoiseCipher(key))
    for i in 0..<50 {
        let bytes = Data(repeating: UInt8(i), count: 1000)
        let frame = try NoiseCrypto.seal(send, JSONSerialization.data(withJSONObject: ["t": "web-data", "sid": i, "data": bytes.base64EncodedString()]))
        let got = try await reader.read(frame).fields
        #expect(got["sid"] as? Int == i && got["data"] as? Data == bytes)
    }
    let other = try NoiseCrypto.seal(send, Data(#"{"t":"screen","data":"AAAA"}"#.utf8))
    #expect(try await reader.read(other).fields["data"] as? String == "AAAA")
    await #expect(throws: (any Error).self) { try await reader.read(other) }  // повтор кадра
    await #expect(throws: RemoteMacError.broken("not json")) { try await reader.read(NoiseCrypto.seal(send, Data("[]".utf8))) }
}

/// Связь оборвалась: соединения страницы закрываются, а не висят.
@MainActor
@Test func browserStreamsEndWithTheLink() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let web = EchoWeb()
    net.host.web = web
    let s = session(net, mac, keys)
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    let opened = try await s.webOpen(via: "")
    var events: [RemoteWebEvent] = []
    s.webListen(opened.sid) { events.append($0) }
    s.webSend(opened.sid, Data("a".utf8))
    try await until("ответ") { events == [.data(Data("A".utf8))] }
    s.stop()
    #expect(events.last == .closed)
    // поток прошлого канала не слушается и ничего не шлет
    s.webListen(opened.sid) { events.append($0) }
    #expect(events.count == 3 && events.last == .closed)
}

/// mihomo, который на CONNECT отвечает согласием, а на запрос страницей. Адрес /slow молчит: переход туда успевают остановить.
@MainActor
private final class PageWeb: RemoteWebSource {
    final class Stream: RemoteWebStream {
        var onData: (Data) -> Void = { _ in }
        var got = ""
        let page: String
        /// Перенаправления на миг ответа: WebKit держит соединение открытым и шлет в него запрос позже.
        let moves: () -> [String: String]
        init(_ page: String, _ moves: @escaping () -> [String: String]) { (self.page, self.moves) = (page, moves) }
        func pause(_ on: Bool) {}
        func send(_ data: Data, sent: @escaping @MainActor () -> Void) {
            sent()
            got += String(decoding: data, as: UTF8.self)
            guard got.hasSuffix("\r\n\r\n") else { return }
            if got.hasPrefix("CONNECT"), !got.contains("GET ") { return onData(Data("HTTP/1.1 200 OK\r\n\r\n".utf8)) }
            if let to = got.components(separatedBy: "GET ").last?.split(separator: " ").first.flatMap({ moves()[String($0)] }) {
                return onData(Data("HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            }
            if got.contains("GET /slow ") { return }
            let page = self.page
            onData(Data("HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)".utf8))
        }
        func close() {}
    }
    var page = "<title>тот Mac</title>ok"
    /// Какие пути отвечают перенаправлением и куда.
    var moves: [String: String] = [:]
    var streams: [Stream] = []
    func asked(_ host: String) -> Bool { streams.contains { $0.got.hasPrefix("CONNECT \(host):") } }
    func webRoute(via: String?) -> Result<RemoteWebRoute, RemoteRefusal> { .success(RemoteWebRoute(port: 1, zone: "Asia/Almaty", language: nil, exit: "KZ")) }
    func connect(port: Int, onData: @escaping (Data) -> Void, onClose: @escaping () -> Void) -> RemoteWebStream {
        let s = Stream(page) { [weak self] in self?.moves ?? [:] }
        s.onData = onData
        streams.append(s)
        return s
    }
}

/// Настоящий WebKit: страница приходит потоком с того Mac.
@MainActor
@Test func pageLoadsThroughTheOtherMac() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let web = PageWeb()
    net.host.web = web
    let s = session(net, mac, keys)
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    var here = true
    let tunnel = RemoteMacTunnel(macName: "Mac mini", via: "") { here ? s : nil }
    let model = BrowserModel(store: .nonPersistent(), port: 1, remote: tunnel)
    model.exit.holdsProxy = true
    model.load(URL(string: "http://example.com/")!)
    #expect(model.starting)
    for _ in 0..<500 where model.webView.title != "тот Mac" { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.webView.title == "тот Mac" && model.proxyUp && model.error == nil && model.identity.zone == "Asia/Almaty")
    // WebKit отдал пароль, который ему дали, а дальше этого Mac он не ушел
    #expect(web.streams.contains { $0.got.contains("example.com:80") } && !web.streams.contains { $0.got.lowercased().contains("proxy-authorization") })
    // без имени браузера Google отдает упрощенную страницу и не пускает вход
    let agent = try await model.webView.evaluateJavaScript("navigator.userAgent") as? String
    #expect(agent?.contains(" Version/") == true && agent?.contains(" Safari/605.1.15") == true)
    // окно ушло от того Mac: страница не открывается и говорит почему
    here = false
    model.load(URL(string: "http://example.com:3001/")!)
    for _ in 0..<500 where model.holdError == nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.holdError == BrowserModel.problem(RemoteMacError.refused("away")) && !model.proxyUp)
    // вернулись и нажали «Повторить»
    here = true
    model.reload()
    for _ in 0..<500 where model.webView.url?.port != 3001 || model.loading { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.webView.url?.port == 3001 && model.holdError == nil)
    // localhost WebKit открыл бы на этом Mac, мимо потока: окно отказывает само
    let streams = web.streams.count
    model.load(URL(string: "http://localhost:3000/")!)
    #expect(model.error?.contains("Mac mini") == true && web.streams.count == streams)
    #expect(BrowserModel.loopback(URL(string: "http://[::1]:80/")!) && BrowserModel.loopback(URL(string: "http://a.localhost/")!)
            && BrowserModel.loopback(URL(string: "http://127.1.2.3/")!) && !BrowserModel.loopback(URL(string: "http://192.168.1.2/")!))
    model.close()
    #expect(!tunnel.running)
}

@Test func homeNetworkAddresses() {
    for url in ["http://10.0.0.1/", "https://172.16.0.1:8443/a", "http://172.31.9.9/", "http://192.168.1.1", "http://169.254.1.1/", "http://[::ffff:192.168.1.1]/", "http://[fd00::1]/"] {
        #expect(RemoteLan.isPrivate(URL(string: url)), "\(url)")
    }
    for url in ["http://11.0.0.1/", "http://172.32.0.1/", "http://192.169.1.1/", "http://8.8.8.8/", "http://10.example.com/", "http://192.168.example.com/", "about:blank"] {
        #expect(!RemoteLan.isPrivate(URL(string: url)), "\(url)")
    }
    #expect(!RemoteLan.isPrivate(nil))
}

/// Настоящий WebKit: страница из интернета не дотягивается до домашней сети того Mac, а набранный адрес открывается.
@MainActor
@Test func internetPageDoesNotReachTheHomeNetwork() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let web = PageWeb()
    net.host.web = web
    let s = session(net, mac, keys)
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    let model = BrowserModel(store: .nonPersistent(), port: 1, remote: RemoteMacTunnel(macName: "Mac mini", via: "") { s })
    model.exit.holdsProxy = true
    func opened(_ host: String) async throws {
        for _ in 0..<500 where model.webView.title != "ready " + host { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.webView.url?.host == host && model.webView.title == "ready " + host)
    }
    // заголовок меняется, когда кончились и свой запрос, и чужие. Адрес в нем нужен: пока новая страница не пришла,
    // WebKit отдает ее адрес вместе с заголовком прежней
    web.page = """
        <script>
        const go = u => fetch(u, {mode: "no-cors"}).then(() => "ok", () => "no")
        const img = u => new Promise(r => { const i = new Image(); i.onload = i.onerror = () => r("img"); i.src = u })
        Promise.all([go("http://192.168.1.1/a"), go("http://10.0.0.7:8080/a"), img("http://172.20.1.1/a.png"), go("http://other.example.com/a")]).then(() => document.title = "ready " + location.hostname)
        </script>
        """
    model.load(URL(string: "http://example.com/")!)
    try await opened("example.com")
    #expect(web.asked("other.example.com") && !web.asked("192.168.1.1") && !web.asked("10.0.0.7") && !web.asked("172.20.1.1"))
    // переход туда же
    _ = try? await model.webView.evaluateJavaScript("location.href = 'http://192.168.1.1/'")
    try await until("отказ") { model.error != nil }
    #expect(model.error?.contains("192.168.1.1") == true && model.error?.contains("Mac mini") == true && !web.asked("192.168.1.1"))
    // набрал сам: открывается, и страница этой сети видит соседей
    model.go("http://192.168.1.1/")
    try await opened("192.168.1.1")
    #expect(model.error == nil && web.asked("192.168.1.1") && web.asked("10.0.0.7") && web.asked("172.20.1.1"))
    model.close()
}

/// Скрипты, которые живут отдельно от страницы, в окне другого Mac выключены, а в своем браузере остались.
@MainActor
@Test func remoteBrowserHasNoSharedOrServiceWorkers() {
    let there = BrowserExit(store: .nonPersistent(), port: 1, remote: RemoteMacTunnel(macName: "Mac mini", via: "") { nil }).configuration().preferences
    let here = BrowserExit(store: .nonPersistent(), port: 1).configuration().preferences
    for key in ["SharedWorkerEnabled", "ServiceWorkersEnabled"] {
        // nil: WebKit переименовал настройку, и защита больше не работает
        #expect(there.isOn(key) == false && here.isOn(key) == true, "\(key)")
    }
    #expect(there.isOn("НетТакой") == nil)
}

/// Настоящий WebKit и настоящие 302: сайт отвечает перенаправлением на адрес домашней сети. Как бы ни начался переход, ответ
/// решает сайт, а не человек.
@MainActor
@Test func redirectDoesNotReachTheHomeNetwork() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let web = PageWeb()
    net.host.web = web
    let s = session(net, mac, keys)
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    let exit = BrowserExit(store: .nonPersistent(), port: 1, remote: RemoteMacTunnel(macName: "Mac mini", via: "") { s })
    exit.holdsProxy = true
    let tabs = BrowserTabs(exit: exit)
    defer { tabs.closeAll() }
    let model = tabs.current
    web.page = "<script>document.title = 'ready ' + location.host + location.pathname</script><a id=l href='/link'>x</a><a id=d download href='/file'>x</a>"
    func opened(_ page: String) async throws {
        for _ in 0..<500 where model.webView.title != "ready " + page || model.webView.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.webView.title == "ready " + page)
    }
    func refused(_ what: String, _ host: String, _ go: () -> Void) async throws {
        go()
        for _ in 0..<150 where !tabs.tabs.contains(where: { $0.error != nil }) && !web.asked(host) { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!web.asked(host), "\(what): запрос дошел")
        #expect(tabs.tabs.contains { $0.error?.contains(host) == true }, "\(what): отказ не показан")
        tabs.tabs.filter { $0 !== model }.forEach { tabs.close($0) }
    }
    func script(_ js: String) { model.webView.evaluateJavaScript(js, completionHandler: nil) }
    // у каждого способа свой адрес: видно, какой из них дошел
    web.moves = ["/script": "http://192.168.3.1/", "/link": "http://192.168.3.2/", "/file": "http://192.168.3.3/", "/window": "http://192.168.3.4/", "/typed": "http://192.168.3.5/",
                 "/fetch": "http://192.168.3.6/"]
    for (what, host, js) in [("переход", "192.168.3.1", "location.href = '/script'"), ("ссылка", "192.168.3.2", "document.getElementById('l').click()"),
                             ("скачивание", "192.168.3.3", "document.getElementById('d').click()"), ("окно", "192.168.3.4", "window.open('/window')"),
                             ("окно сразу туда", "192.168.4.1", "window.open('http://192.168.4.1/')"), ("пустое окно", "192.168.4.2", "window.open('about:blank').location = 'http://192.168.4.2/'")] {
        model.go("http://example.com/")
        try await opened("example.com/")
        try await refused(what, host) { script(js) }
    }
    model.go("http://example.com/")
    try await opened("example.com/")
    try await refused("набранный адрес", "192.168.3.5") { model.go("http://example.com/typed") }
    script("fetch('/fetch', {mode: 'no-cors'}).finally(() => document.title = 'fetched')")
    for _ in 0..<200 where model.webView.title != "fetched" { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.webView.title == "fetched" && !web.asked("192.168.3.6"))
    // страница открылась, а на обновлении отвечает иначе
    model.go("http://example.com/again")
    try await opened("example.com/again")
    web.moves["/again"] = "http://192.168.3.7/"
    try await refused("обновление", "192.168.3.7") { model.reload() }
    // со страницы роутера на сайт, а тот обратно в домашнюю сеть
    model.go("http://192.168.1.1/")
    try await opened("192.168.1.1/")
    web.moves["/back"] = "http://192.168.3.8/"
    try await refused("сайт со страницы роутера", "192.168.3.8") { script("location.href = 'http://example.com/back'") }
    // уход на сайт остановили: страница роутера на экране и работает как раньше
    script("location.href = 'http://example.com/slow'")
    try await until("переход начался") { model.webView.isLoading }
    model.stop()
    script("location.href = 'http://192.168.1.9/'")
    try await opened("192.168.1.9/")
    // роутер сам переводит к себе и к соседу, назад к нему тоже можно
    web.moves["/login"] = "http://192.168.1.2/"
    model.go("http://192.168.1.1/login")
    try await opened("192.168.1.2/")
    model.go("http://example.com/")
    try await opened("example.com/")
    model.webView.goBack()
    try await opened("192.168.1.2/")
    #expect(model.error == nil)
}

/// Внешний адрес внутри `::ffff:` не делает страницу своей в домашней сети.
@MainActor
@Test func publicAddressInIPv6IsNotTheHomeNetwork() async throws {
    let net = Net(), keys = FakeKeys(), mac = try await paired(net, keys)
    let web = PageWeb()
    net.host.web = web
    let s = session(net, mac, keys)
    s.start()
    defer { s.stop() }
    try await until("связь") { s.connection == .online }
    let model = BrowserModel(store: .nonPersistent(), port: 1, remote: RemoteMacTunnel(macName: "Mac mini", via: "") { s })
    model.exit.holdsProxy = true
    defer { model.close() }
    web.page = """
        <script>
        const go = u => fetch(u, {mode: "no-cors"}).then(() => 0, () => 0)
        Promise.all(["192.168.1.1", "10.0.0.7", "[::ffff:192.168.1.9]", "[fd00::1]", "[fe80::1]", "other.example.com"].map(h => go(`http://${h}/a`))).then(() => document.title = "ready")
        </script>
        """
    model.load(URL(string: "http://[::ffff:203.0.113.5]/")!)
    for _ in 0..<500 where model.webView.title != "ready" { try await Task.sleep(for: .milliseconds(20)) }
    #expect(model.webView.title == "ready" && web.asked("other.example.com"))
    for host in ["192.168.1.1", "10.0.0.7", "[::ffff:c0a8:109]", "[fd00::1]", "[fe80::1]"] { #expect(!web.asked(host), "\(host)") }
}

@MainActor @Test func remoteNewSessionRouteFollowsThatMac() throws {
    let routes = RemoteRoutes(subs: [.init(name: "main")], cascadeExit: nil,
                              defaults: ["claude": .init(mode: "direct"), "codex": .init(mode: "proxy", via: "main"), "agy": .init(mode: "ask")])
    func start(_ agent: String, _ direct: Bool = true) -> RemoteRoute? { RemoteNewSessionSheet.startRoute(routes, agent: agent, canDirect: direct) }
    #expect(start("claude") == .direct && start("claude", false) == .proxy(""))
    #expect(start("codex") == .proxy("main") && start("agy") == nil)
    // без proxy напрямую выбирает человек
    #expect(RemoteNewSessionSheet.startRoute(nil, agent: "claude", canDirect: true) == nil)
}

@MainActor @Test func remoteMacOpensDirectWithFilesAndMovesCodex() async throws {
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    s.start()
    defer { s.stop() }
    try await until("online") { s.connection == .online }
    let project = try await s.projects().projects[0].id
    let path = try await s.upload(.project(project), name: "log.txt", data: Data("x".utf8))
    #expect(path.hasSuffix("/log.txt"))
    #expect(try await s.open(project: project, agent: "claude", text: path, route: .direct) == "new")
    #expect(net.tabs.openedRoute == .direct)
    #expect(try await s.moveToClaude("a", direct: false) == "moved")
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.moveToClaude("a", direct: true) }
}

@MainActor @Test func remoteCodexChoiceChecksTheLiveDialogBeforeSendingKeysOrText() async throws {
    _ = NSApplication.shared
    let net = Net(), keys = FakeKeys(), s = session(net, try await paired(net, keys), keys)
    let workspace = Workspace()
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", agent: .codex, direct: true, demoScreen: "/dev/null"))
    let id = tab.id.uuidString
    workspace.tabs = [tab]
    net.host.source = workspace
    s.start()
    defer { s.stop(); tab.terminate() }
    try await until("online") { s.connection == .online }
    func render(_ lines: [String]) {
        tab.view.feed(text: "\u{1b}[2J\u{1b}[H" + lines.joined(separator: "\r\n"))
    }
    render(["• Queued follow-up inputs", "? 2 questions", "⇧← to answer", "› Ask Codex to do anything"])
    let queued = try await s.screen(id)
    let first = try #require(queued.choice)
    try await s.choose(id, first, key: "shift-left")
    render(["• Queued follow-up inputs", "Choose a color?", "1. Red", "2. Blue", "› 3. Other", "enter submit   ⌃] skip   ⇧→ main prompt"])
    let expanded = try await s.screen(id)
    let mark = try #require(expanded.choice?.answerMark)
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.choose(id, first, key: "shift-left") }
    try await s.send(id, text: "Green", answerMark: mark)
    render(["Folder access", "/tmp/project", "Trust this folder?", "› 1. Trust and continue", "  2. Open restricted", "enter continue · esc back"])
    await #expect(throws: RemoteMacError.refused("gone")) { try await s.send(id, text: "1", answerMark: mark) }
    let folder = try await s.screen(id)
    try await s.choose(id, #require(folder.choice), key: "2")
}
