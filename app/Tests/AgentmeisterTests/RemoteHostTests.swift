import CryptoKit
import Foundation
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

@Test func remoteDeviceNameIsTrimmedAndCleaned() {
    let long = String(repeating: "x", count: 60)
    #expect(RemoteHost.device(Data(#"{"device":"\#(long)"}"#.utf8)).count == 40)
    #expect(RemoteHost.device(Data(#"{"device":"Pixel\u0000\u0008 9"}"#.utf8)) == "Pixel 9")
    #expect(RemoteHost.device(Data(#"{"name":"","device":"iPad"}"#.utf8)) == "iPad")
    #expect(RemoteHost.device(Data("junk".utf8)) == "")
}
